# This file is a part of Julia. License is MIT: https://julialang.org/license

# data stored by the owner of a remote reference
def_rv_channel() = Channel(1)
mutable struct RemoteValue
    c::AbstractChannel
    clientset::BitSet # Set of workerids that have a reference to this channel.
                      # Keeping ids instead of a count aids in cleaning up upon
                      # a worker exit.

    waitingfor::Int   # processor we need to hear from to fill this, or 0

    synctake::Union{ReentrantLock, Nothing}  # A lock used to synchronize the
                      # specific case of a local put! / remote take! on an
                      # unbuffered store. github issue #29932

    function RemoteValue(c)
        c_is_buffered = false
        try
            c_is_buffered = isbuffered(c)
        catch
        end

        if c_is_buffered
            return new(c, BitSet(), 0, nothing)
        else
            return new(c, BitSet(), 0, ReentrantLock())
        end
    end
end

wait(rv::RemoteValue) = wait(rv.c)

# A wrapper type to handle issue #29932 which requires locking / unlocking of
# RemoteValue.synctake outside of lexical scope.
struct SyncTake
    v::Any
    rv::RemoteValue
end

## core messages: do, call, fetch, wait, ref, put! ##
struct RemoteException <: Exception
    pid::Int
    captured::CapturedException
end

"""
    capture_exception(ex::RemoteException, bt)

Returns `ex::RemoteException` which has already captured a backtrace (via it's [`CapturedException`](@ref) field `captured`).
"""
Base.capture_exception(ex::RemoteException, bt) = ex

"""
    RemoteException(captured)

Exceptions on remote computations are captured and rethrown locally.  A `RemoteException`
wraps the `pid` of the worker and a captured exception. A `CapturedException` captures the
remote exception and a serializable form of the call stack when the exception was raised.
"""
RemoteException(captured) = RemoteException(myid(), captured)
function showerror(io::IO, re::RemoteException)
    (re.pid != myid()) && print(io, "On worker ", re.pid, ":\n")
    showerror(io, re.captured)
end

function run_work_thunk(thunk::Function, print_error::Bool)
    local result
    try
        result = thunk()
    catch err
        ce = CapturedException(err, catch_backtrace())
        result = RemoteException(ce)
        print_error && showerror(stderr, ce)
    end
    return result
end
function run_work_thunk_remotevalue(rv::RemoteValue, thunk)
    put!(rv, run_work_thunk(thunk, false))
    nothing
end

## Interrupting remotely-submitted work
#
# `interrupt(pid)` delivers SIGINT to the worker process, which cancels the
# process's current ^C-episode cancellation source. A worker has no REPL to
# scope that episode to a work item, so it manages the episode around the
# remotely-submitted work instead: while at least one remote request is
# executing, an episode source is installed and every request thunk runs in
# its scope, so a SIGINT cancels exactly the in-flight requests (each failing
# with a `RemoteException` wrapping the `CancellationRequest`); when the last
# request completes, the episode is closed again, making a SIGINT of an idle
# worker a no-op. Everything else - in particular the message-serving
# infrastructure and the delivery of the responses (which must not be aborted
# by the level-triggered cancellation of the request it reports) - runs
# outside the scope.
const _interrupt_scope_lock = ReentrantLock()
const _interrupt_scope_refcount = Ref(0)
const _interrupt_scope_token = Ref{Union{Base.CancellationToken, Nothing}}(nothing)

function _interrupt_scope_enter()
    lock(_interrupt_scope_lock)
    try
        tok = _interrupt_scope_token[]
        # Arm on the first request, and re-arm after a ^C consumed the
        # previous source (work still unwinding stays governed by - and
        # detached with - the consumed source, like the REPL's
        # per-evaluation re-arm).
        if tok === nothing || Base.sigint_active_severity(tok.source) !== nothing
            tok = Base.sigint_new_episode!()
            _interrupt_scope_token[] = tok
        end
        # The foreground-task fallback carries the delivery to code without a
        # published token binding (e.g. an interpreted top-level loop). Only
        # one request can be the fallback target - point it at the most
        # recent one (delivery to the others works through their token
        # registrations and bindings).
        Base._sigint_foreground_task[] = current_task()
        _interrupt_scope_refcount[] += 1
        return tok
    finally
        unlock(_interrupt_scope_lock)
    end
end

function _interrupt_scope_exit()
    lock(_interrupt_scope_lock)
    try
        if (_interrupt_scope_refcount[] -= 1) == 0
            _interrupt_scope_token[] = nothing
            Base.sigint_close_episode!()
        end
    finally
        unlock(_interrupt_scope_lock)
    end
end

function run_under_interrupt_scope(f)
    # On the master the ^C episode belongs to the interactive session; only
    # workers scope it to remotely-submitted work.
    myid() == 1 && return f()
    tok = _interrupt_scope_enter()
    request_tok = Base.CANCEL_TOKEN[]
    if request_tok !== nothing
        tok = Base.CancellationToken(Base.CancellationTokenSource(request_tok, tok))
    end
    try
        return Base.ScopedValues.with(f, Base.CANCEL_TOKEN => tok)
    finally
        _interrupt_scope_exit()
    end
end

function schedule_call(rid, thunk)
    return lock(client_refs) do
        rv = RemoteValue(def_rv_channel())
        (PGRP::ProcessGroup).refs[rid] = rv
        push!(rv.clientset, rid.whence)
        errormonitor(@async run_work_thunk_remotevalue(rv, thunk))
        return rv
    end
end


function deliver_result(sock::IO, msg, oid, value)
    #print("$(myid()) sending result $oid\n")
    if msg === :call_fetch || isa(value, RemoteException)
        val = value
    else
        val = :OK
    end
    try
        send_msg_now(sock, MsgHeader(oid), ResultMsg(val))
    catch e
        # terminate connection in case of serialization error
        # otherwise the reading end would hang
        # a worker's stderr is a pipe to its master (see `start_worker`), so reporting can
        # itself throw EPIPE; the teardown below has to run either way
        try
            @error "Fatal error on process $(myid())" exception=e,catch_backtrace()
        catch
        end
        wid = worker_id_from_socket(sock)
        close(sock)
        if myid()==1
            rmprocs(wid)
        elseif wid == 1
            exit(1)
        else
            remote_do(rmprocs, 1, wid)
        end
    end
end

struct PendingCallFetch
    task::Task
    source::Base.CancellationTokenSource
end

const _pending_call_fetches_lock = ReentrantLock()
const _pending_call_fetches = Dict{Int, Vector{PendingCallFetch}}()

function register_pending_call_fetch(pid::Int, pending::PendingCallFetch)
    @lock _pending_call_fetches_lock begin
        push!(get!(_pending_call_fetches, pid, PendingCallFetch[]), pending)
    end
end

function unregister_pending_call_fetch(pid::Int, task::Task)
    @lock _pending_call_fetches_lock begin
        pending = get(_pending_call_fetches, pid, nothing)
        pending === nothing && return
        filter!(p -> p.task !== task, pending)
        isempty(pending) && delete!(_pending_call_fetches, pid)
    end
end

function cancel_pending_call_fetches(pid::Int)
    pending = @lock _pending_call_fetches_lock copy(get(_pending_call_fetches, pid, PendingCallFetch[]))
    for p in pending
        Base.cancel!(p.source)
    end
end

## message event handlers ##
function process_messages(r_stream::TCPSocket, w_stream::TCPSocket, incoming::Bool=true)
    errormonitor(@async process_tcp_streams(r_stream, w_stream, incoming))
end

function process_tcp_streams(r_stream::TCPSocket, w_stream::TCPSocket, incoming::Bool)
    Sockets.nagle(r_stream, false)
    Sockets.quickack(r_stream, true)
    wait_connected(r_stream)
    if r_stream != w_stream
        Sockets.nagle(w_stream, false)
        Sockets.quickack(w_stream, true)
        wait_connected(w_stream)
    end
    message_handler_loop(r_stream, w_stream, incoming)
end

"""
    process_messages(r_stream::IO, w_stream::IO, incoming::Bool=true)

Called by cluster managers using custom transports. It should be called when the custom
transport implementation receives the first message from a remote worker. The custom
transport must manage a logical connection to the remote worker and provide two
`IO` objects, one for incoming messages and the other for messages addressed to the
remote worker.
If `incoming` is `true`, the remote peer initiated the connection.
Whichever of the pair initiates the connection sends the cluster cookie and its
Julia version number to perform the authentication handshake.

See also [`cluster_cookie`](@ref).
"""
function process_messages(r_stream::IO, w_stream::IO, incoming::Bool=true)
    errormonitor(@async message_handler_loop(r_stream, w_stream, incoming))
end

function message_handler_loop(r_stream::IO, w_stream::IO, incoming::Bool)
    wpid=0          # the worker r_stream is connected to.
    boundary = similar(MSG_BOUNDARY)
    try
        version = process_hdr(r_stream, incoming)
        serializer = ClusterSerializer(r_stream)

        # The first message will associate wpid with r_stream
        header, msg = read_msg(r_stream, serializer, boundary)
        handle_msg(msg, header, r_stream, w_stream, version)
        wpid = worker_id_from_socket(r_stream)
        @assert wpid > 0

        if wpid == 1 && myid() != 1
            # this worker should not outlive its connection to master
            exiter = @task exit(1)
            exiter.sticky = false
            if isdefined(Base, :schedule_on_notify!)
                Base.schedule_on_notify!(current_task(), exiter)
            else
                Base._wait2(current_task(), exiter)
            end
        end

        while true
            reset_state(serializer)
            header = deserialize_hdr_raw(r_stream)
            # println("header: ", header)

            try
                msg = invokelatest(deserialize_msg, serializer)
            catch e
                # Deserialization error; discard bytes in stream until boundary found
                boundary_idx = 1
                while true
                    # This may throw an EOF error if the terminal boundary was not written
                    # correctly, triggering the higher-scoped catch block below
                    byte = read(r_stream, UInt8)
                    if byte == MSG_BOUNDARY[boundary_idx]
                        boundary_idx += 1
                        if boundary_idx > length(MSG_BOUNDARY)
                            break
                        end
                    else
                        boundary_idx = 1
                    end
                end

                # remotecalls only rethrow RemoteExceptions. Any other exception is treated as
                # data to be returned. Wrap this exception in a RemoteException.
                remote_err = RemoteException(myid(), CapturedException(e, catch_backtrace()))
                # println("Deserialization error. ", remote_err)
                if !null_id(header.response_oid)
                    ref = lookup_ref(header.response_oid)
                    put!(ref, remote_err)
                end
                if !null_id(header.notify_oid)
                    deliver_result(w_stream, :call_fetch, header.notify_oid, remote_err)
                end
                continue
            end
            readbytes!(r_stream, boundary, length(MSG_BOUNDARY))

            # println("got msg: ", typeof(msg))
            # Deregistration can remove the socket mapping before this message is handled.
            handle_msg(msg, header, r_stream, w_stream, version, wpid)
        end
    catch e
        oldstate = W_UNKNOWN_STATE

        # Check again as it may have been set in a message handler but not propagated to the calling block above
        if wpid < 1
            wpid = worker_id_from_socket(r_stream)
        end

        if wpid < 1
            # reporting may throw (see `deliver_result`); the cleanup below still runs
            try
                println(stderr, e, CapturedException(e, catch_backtrace()))
                println(stderr, "Process($(myid())) - Unknown remote, closing connection.")
            catch
            end
        elseif !(wpid in map_del_wrkr)
            werr = worker_from_id(wpid)
            oldstate = @atomic werr.state
            set_worker_state(werr, W_TERMINATED)

            # If unhandleable error occurred talking to pid 1, exit
            # the exit armed above covers this too, should the report below throw
            if wpid == 1
                if isopen(w_stream)
                    @error "Fatal error on process $(myid())" exception=e,catch_backtrace()
                end
                exit(1)
            end

            # Will treat any exception as death of node and cleanup
            # since currently we do not have a mechanism for workers to reconnect
            # to each other on unhandled errors
            deregister_worker(wpid)
        end

        close(r_stream)
        close(w_stream)

        if (myid() == 1) && (wpid > 1)
            if oldstate != W_TERMINATING
                println(stderr, "Worker $wpid terminated.")
                rethrow()
            end
        end

        return nothing
    end
end

function process_hdr(s, validate_cookie)
    if validate_cookie
        cookie = read(s, HDR_COOKIE_LEN)
        if length(cookie) < HDR_COOKIE_LEN
            error("Cookie read failed. Connection closed by peer.")
        end

        self_cookie = cluster_cookie()
        for i in 1:HDR_COOKIE_LEN
            if UInt8(self_cookie[i]) != cookie[i]
                error("Process($(myid())) - Invalid connection credentials sent by remote.")
            end
        end
    end

    # When we have incompatible julia versions trying to connect to each other,
    # and can be detected, raise an appropriate error.
    # For now, just return the version.
    version = read(s, HDR_VERSION_LEN)
    if length(version) < HDR_VERSION_LEN
        error("Version read failed. Connection closed by peer.")
    end

    return VersionNumber(strip(String(version)))
end

function handle_msg(msg::CallMsg{:call}, header, r_stream, w_stream, version)
    schedule_call(header.response_oid, ()->run_under_interrupt_scope(()->invokelatest(msg.f, msg.args...; msg.kwargs...)))
end
function handle_msg(msg, header, r_stream, w_stream, version, pid)
    handle_msg(msg, header, r_stream, w_stream, version)
end

function handle_msg(msg::CallMsg{:call_fetch}, header, r_stream, w_stream, version, pid)
    source = Base.CancellationTokenSource()
    task = @task begin
        try
            v = Base.ScopedValues.with(Base.CANCEL_TOKEN => Base.CancellationToken(source)) do
                run_work_thunk(()->run_under_interrupt_scope(()->invokelatest(msg.f, msg.args...; msg.kwargs...)), false)
            end
            if isa(v, SyncTake)
                try
                    if !Base.iscancelled(source)
                        deliver_result(w_stream, :call_fetch, header.notify_oid, v.v)
                    end
                finally
                    unlock(v.rv.synctake::ReentrantLock)
                end
            elseif !Base.iscancelled(source)
                    deliver_result(w_stream, :call_fetch, header.notify_oid, v)
            end
            nothing
        finally
            unregister_pending_call_fetch(pid, current_task())
        end
    end
    register_pending_call_fetch(pid, PendingCallFetch(task, source))
    errormonitor(schedule(task))
end

function handle_msg(msg::CallWaitMsg, header, r_stream, w_stream, version)
    errormonitor(@async begin
        rv = schedule_call(header.response_oid, ()->run_under_interrupt_scope(()->invokelatest(msg.f, msg.args...; msg.kwargs...)))
        deliver_result(w_stream, :call_wait, header.notify_oid, fetch(rv.c))
        nothing
    end)
end

function handle_msg(msg::RemoteDoMsg, header, r_stream, w_stream, version)
    errormonitor(@async run_work_thunk(()->run_under_interrupt_scope(()->invokelatest(msg.f, msg.args...; msg.kwargs...)), true))
end

function handle_msg(msg::ResultMsg, header, r_stream, w_stream, version)
    put!(lookup_ref(header.response_oid), msg.value)
end

function handle_msg(msg::IdentifySocketMsg, header, r_stream, w_stream, version)
    throw_if_cluster_manager_unassigned()

    # register a new peer worker connection
    w = Worker(msg.from_pid, r_stream, w_stream, cluster_manager[]; version=version)::Worker
    send_connection_hdr(w, false)
    send_msg_now(w, MsgHeader(), IdentifySocketAckMsg())
    notify(w.initialized)
end

function handle_msg(msg::IdentifySocketAckMsg, header, r_stream, w_stream, version)
    w = map_sock_wrkr[r_stream]
    w.version = version
end

function handle_msg(msg::JoinPGRPMsg, header, r_stream, w_stream, version)
    throw_if_cluster_manager_unassigned()

    LPROC.id = msg.self_pid
    controller = Worker(1, r_stream, w_stream, cluster_manager[]; version=version)::Worker
    notify(controller.initialized)
    register_worker(LPROC)
    topology(msg.topology)

    if !msg.enable_threaded_blas
        Base.disable_library_threading()
    end

    lazy = msg.lazy
    PGRP.lazy = lazy

    @sync for (connect_at, rpid) in msg.other_workers
        wconfig = WorkerConfig()
        wconfig.connect_at = connect_at

        let rpid=rpid, wconfig=wconfig
            if lazy
                # The constructor registers the object with a global registry.
                Worker(rpid, ()->connect_to_peer(cluster_manager[], rpid, wconfig))
            else
                @async connect_to_peer(cluster_manager[], rpid, wconfig)
            end
        end
    end

    send_connection_hdr(controller, false)
    send_msg_now(controller, MsgHeader(RRID(0,0), header.notify_oid), JoinCompleteMsg(Sys.CPU_THREADS, getpid()))
end

function connect_to_peer(manager::ClusterManager, rpid::Int, wconfig::WorkerConfig)
    try
        (r_s, w_s) = connect(manager, rpid, wconfig)
        w = Worker(rpid, r_s, w_s, manager; config=wconfig)::Worker
        process_messages(w.r_stream, w.w_stream, false)
        send_connection_hdr(w, true)
        send_msg_now(w, MsgHeader(), IdentifySocketMsg(myid()))
        notify(w.initialized)
    catch e
        # reporting may throw (see `deliver_result`); the exit below still runs
        try
            @error "Error on $(myid()) while connecting to peer $rpid, exiting" exception=e,catch_backtrace()
        catch
        end
        exit(1)
    end
end

function handle_msg(msg::JoinCompleteMsg, header, r_stream, w_stream, version)
    w = map_sock_wrkr[r_stream]
    environ = something(w.config.environ, Dict())
    environ[:cpu_threads] = msg.cpu_threads
    w.config.environ = environ
    w.config.ospid = msg.ospid
    w.version = version

    ntfy_channel = lookup_ref(header.notify_oid)
    put!(ntfy_channel, w.id)

    push!(default_worker_pool(), w.id)
end
