# ACP Client — Main Client Class
#
# The `Client` class is the primary interface for communicating with an
# ACP-compatible coding agent. It manages:
#
#   - Transport lifecycle (connection, disconnection)
#   - JSON-RPC 2.0 request/response correlation via pending request channels
#   - Background message dispatch (reader loop in a fiber)
#   - All ACP protocol methods: initialize, authenticate, session/new,
#     session/prompt, session/cancel, etc.
#   - Handling of agent-initiated methods (e.g., session/request_permission)
#   - Event callbacks for notifications (session/update)
#
# Concurrency model:
#   The client spawns a dispatcher fiber that reads from the transport
#   and routes messages to the appropriate handler:
#     - Responses go to pending request channels (keyed by request ID)
#     - Notifications go to registered callback blocks
#     - Agent-initiated requests go to registered method handlers, each
#       run in its own fiber so a blocking handler can't stall the reader
#
# Usage:
#   ```
# transport = ACP::ProcessTransport.new("my-agent")
# client = ACP::Client.new(transport)
# client.initialize_connection
# session = client.session_new("/path/to/project")
# client.session_prompt(session.session_id, "Hello, agent!")
#   ```

require "json"
require "log"
require "set"
require "uri"
require "./protocol/types"
require "./protocol/session_fork"
require "./protocol/client_methods"
require "./protocol/form_elicitation"
require "./transport"
require "./mcp_provider"
require "./errors"
require "./subagents"
require "./cursors"
require "./session_choices"

module ACP
  # Logger for client-level diagnostics.
  ClientLog = ::Log.for("acp.client")

  # Alias for the callback type used to handle session updates.
  alias UpdateHandler = Protocol::SessionUpdateParams -> Nil

  # Alias for the callback type used to handle agent-initiated requests
  # like `session/request_permission`. The handler receives the raw
  # params as JSON::Any and must return a JSON::Any result.
  alias AgentRequestHandler = (String, JSON::Any) -> JSON::Any

  # Alias for a generic notification callback. Receives the method
  # name and raw params.
  alias NotificationHandler = (String, JSON::Any?) -> Nil

  # Typed Client Method Handlers
  # These aliases provide strongly-typed handlers for agent-initiated
  # client methods (fs/*, terminal/*), as defined in the ACP spec.
  # See: https://agentclientprotocol.com/protocol/file-system
  # See: https://agentclientprotocol.com/protocol/terminals

  # Handler for `fs/read_text_file` requests from the agent.
  alias ReadTextFileHandler = Protocol::ReadTextFileParams -> Protocol::ReadTextFileResult

  # Handler for `fs/write_text_file` requests from the agent.
  alias WriteTextFileHandler = Protocol::WriteTextFileParams -> Protocol::WriteTextFileResult

  # Handler for `terminal/create` requests from the agent.
  alias CreateTerminalHandler = Protocol::CreateTerminalParams -> Protocol::CreateTerminalResult

  # Handler for `terminal/output` requests from the agent.
  alias TerminalOutputHandler = Protocol::TerminalOutputParams -> Protocol::TerminalOutputResult

  # Handler for `terminal/release` requests from the agent.
  alias ReleaseTerminalHandler = Protocol::ReleaseTerminalParams -> Protocol::ReleaseTerminalResult

  # Handler for `terminal/wait_for_exit` requests from the agent.
  alias WaitForTerminalExitHandler = Protocol::WaitForTerminalExitParams -> Protocol::WaitForTerminalExitResult

  # Handler for `terminal/kill` requests from the agent.
  alias KillTerminalHandler = Protocol::KillTerminalParams -> Protocol::KillTerminalResult

  # Handler for `session/request_permission` requests from the agent.
  alias RequestPermissionHandler = Protocol::RequestPermissionParams -> Protocol::RequestPermissionResult

  # Handler for `elicitation/create` requests from the agent.
  alias CreateElicitationHandler = Protocol::CreateElicitationParams -> Protocol::CreateElicitationResult

  # Handler for `elicitation/complete` notifications from the agent.
  alias ElicitationCompleteHandler = Protocol::CompleteElicitationParams -> Nil

  # The state of the client through its lifecycle.
  enum ClientState
    # Client has been created but not yet initialized.
    Created

    # The `initialize` handshake has been completed successfully.
    Initialized

    # A session is active (session/new or session/load succeeded).
    SessionActive

    # The client is shutting down or has been closed.
    Closed
  end

  class Client
    # The current client state.
    getter state : ClientState = ClientState::Created

    # The transport used for communication with the agent.
    getter transport : Transport

    # Agent capabilities received during initialization.
    getter agent_capabilities : Protocol::AgentCapabilities?

    # Agent info received during initialization.
    getter agent_info : Protocol::AgentInfo?

    @v1_initialize_result : Protocol::InitializeResult?
    @v1_initialize_meta : Protocol::RawJson?

    # Authentication methods the agent supports as editable JSON::Any.
    def auth_methods : Array(JSON::Any)?
      @v1_initialize_result.try(&.auth_methods)
    end

    # Advertised authentication methods with exact extension values.
    def auth_methods_raw : Protocol::RawJson?
      @v1_initialize_result.try(&.auth_methods_raw)
    end

    # The protocol version negotiated with the agent.
    getter negotiated_protocol_version : UInt16?

    # The active session ID, if any.
    getter session_id : String?

    # Latest mode state for the given session, or the current session.
    def session_modes(session_id : String? = nil) : Protocol::SessionModeState?
      @pending_mutex.synchronize do
        if sid = session_id || @session_id
          @session_choices[sid].try(&.v1_modes)
        end
      end
    end

    # Latest configuration options for the given session, or the current session.
    def session_config_options(session_id : String? = nil) : Array(Protocol::ConfigOption)?
      @pending_mutex.synchronize do
        if sid = session_id || @session_id
          @session_choices[sid].try(&.v1_options)
        end
      end
    end

    # :nodoc:
    def seed_session_choices(session_id : String, modes : Protocol::SessionModeState?, options : Array(Protocol::ConfigOption)?) : Nil
      @pending_mutex.synchronize { @session_choices.seed(session_id, modes, options) unless @disconnected }
    end

    # Configuration

    # Client capabilities to advertise during initialization.
    property client_capabilities : Protocol::ClientCapabilities

    # Client info to send during initialization.
    property client_info : Protocol::ClientInfo

    # Default request timeout in seconds. Use a finite, nonnegative duration
    # or nil to wait indefinitely. Invalid timeouts fail before the write.
    property request_timeout : Float64? = 30.0

    # Timeout for session/prompt requests (in seconds). Prompts can take
    # significantly longer than other requests, so this defaults to 5 minutes.
    # Use a finite, nonnegative duration or nil to wait indefinitely.
    property prompt_timeout : Float64? = 300.0

    # Resolves custom system prompt modes advertised through an ACP extension.
    property on_system_prompt_mode : Protocol::SystemPromptModeResolver?

    # Callbacks

    # Callback invoked for every `session/update` notification.
    # Set this to handle streaming agent responses, tool calls, etc.
    property on_update : UpdateHandler?

    # Callback invoked for agent-initiated method calls that the client
    # must respond to (e.g., `session/request_permission`). The handler
    # receives the method name and raw params, and must return the
    # result as JSON::Any. If not set, agent requests receive an error.
    property on_agent_request : AgentRequestHandler?

    # Callback invoked for any notification that is NOT `session/update`.
    # Useful for handling custom or future notification types.
    property on_notification : NotificationHandler?

    # Callback invoked when the transport connection is lost.
    property on_disconnect : (-> Nil)?

    # Callback for draft authentication status changes from the Agent.
    property on_auth_status_update : (Protocol::AuthStatusUpdateParams -> Nil)?

    # Typed Client Method Handlers
    # These handlers are invoked when the agent calls the corresponding
    # client method. Register them to provide file system and terminal
    # access to the agent. If a handler is not set but the corresponding
    # capability was advertised, the agent request will fall through to
    # `on_agent_request` or receive a "method not found" error.
    #
    # See: https://agentclientprotocol.com/protocol/file-system
    # See: https://agentclientprotocol.com/protocol/terminals

    # Handler for `fs/read_text_file` — read file contents from the editor.
    # Set this when advertising `fs.readTextFile` capability.
    property on_read_text_file : ReadTextFileHandler?

    # Handler for `fs/write_text_file` — write file contents.
    # Set this when advertising `fs.writeTextFile` capability.
    property on_write_text_file : WriteTextFileHandler?

    # Handler for `terminal/create` — create a new terminal and execute a command.
    # Set this when advertising the `terminal` capability.
    property on_create_terminal : CreateTerminalHandler?

    # Handler for `terminal/output` — get terminal output and exit status.
    # Set this when advertising the `terminal` capability.
    property on_terminal_output : TerminalOutputHandler?

    # Handler for `terminal/release` — release a terminal.
    # Set this when advertising the `terminal` capability.
    property on_release_terminal : ReleaseTerminalHandler?

    # Handler for `terminal/wait_for_exit` — wait for terminal command to exit.
    # Set this when advertising the `terminal` capability.
    property on_wait_for_terminal_exit : WaitForTerminalExitHandler?

    # Handler for `terminal/kill` — kill terminal command without releasing.
    # Set this when advertising the `terminal` capability.
    property on_kill_terminal : KillTerminalHandler?

    # Handler for `session/request_permission` with exact tool data.
    # Takes precedence over `on_agent_request` for this method.
    property on_request_permission : RequestPermissionHandler?

    # Handler for `elicitation/create` — ask the user for input.
    # Set this when advertising `elicitation` capabilities. A request for a
    # mode not advertised there is answered with -32602 without reaching it.
    # See: https://agentclientprotocol.com/protocol/v1/elicitation
    property on_create_elicitation : CreateElicitationHandler?

    # Handler for completion of an accepted URL elicitation. If unset,
    # matching notifications go to `on_notification`.
    property on_elicitation_complete : ElicitationCompleteHandler?

    # Internal State

    # Monotonically increasing request ID counter.
    @next_id : Int64 = 1_i64

    # Map of pending request IDs to their response channels.
    # When we send a request, we create a channel and store it here.
    # The dispatcher fiber sends the response into the channel when
    # it arrives, unblocking the caller.
    private alias PendingResponse = JSON::Any | Protocol::WireFrame | ProtocolError
    private alias ForkCursorGrant = {String, String, UInt64}

    @[Flags]
    private enum V1ResourceMethods
      ReadTextFile
      WriteTextFile
      Terminal
    end

    private record PendingRequest,
      response : Channel(PendingResponse),
      closing_session : String?,
      close_on_missing : Bool,
      creating_session : String?,
      fork_source : String?,
      fork_cursor : ForkCursorGrant?,
      on_result : (String -> Nil)?,
      on_response : (PendingResponse -> Nil)?,
      armed : Bool,
      retirement_order : UInt64? = nil,
      exact_response : Bool = false,
      v1_resource_offer : V1ResourceMethods? = nil,
      v1_initialize_order : UInt64 = 0_u64

    @pending = {} of String => PendingRequest

    # A timed-out close, archive, or v2 delete can still retire runtime.
    private record LateSessionRetirement, session_id : String, write_order : UInt64, close_on_missing : Bool
    @session_lifecycle_order = 0_u64
    @late_session_retirements = {} of String => LateSessionRetirement
    private MAX_LATE_SESSION_RETIREMENTS = 128
    private SESSION_SETUP_METHODS        = {
      Protocol::AgentMethod::SESSION_NEW, Protocol::AgentMethod::SESSION_LOAD,
      Protocol::AgentMethod::SESSION_RESUME, Protocol::AgentMethod::SESSION_FORK,
    }
    private MAX_EARLY_PLAN_IDS     = 64
    private MAX_EARLY_PLAN_ID_SIZE = 64 * 1024

    # V1 session IDs learned through successful setup, guarded by @pending_mutex.
    @known_session_ids = Set(String).new
    @session_choices : SessionChoices
    @v1_boolean_config_supported = false

    # File and terminal callbacks follow the initialize exchange in receive order.
    @v1_resource_methods = V1ResourceMethods::None
    @v1_initialize_write_order = 0_u64
    @v1_initialize_applied_order = 0_u64

    # Negotiated once by the dispatcher before delivering any suggestions.
    @suggestion_content_types : Set(String)?
    @mcp_acp_supported = false

    # Keep v1 history out of the composer until the wire reply, even after a timeout.
    @suggestion_loads = {} of String => String

    # Mutex for thread-safe access to @pending (though Crystal fibers
    # are cooperative, this protects against unexpected scheduling).
    @pending_mutex : Mutex = Mutex.new

    # Set by `drain_pending_requests`: the connection is gone, so a new
    # request must not register (nothing would ever answer or drain it).
    # Guarded by `@pending_mutex`.
    @disconnected : Bool = false

    # Matches v2 initialize replies before dispatching later frames.
    @initialize_request : String?
    @v2_initialization_result : Protocol::V2::InitializeResult?
    @v2_request_sent = false
    @v2_request_operations = 0
    @v2_initialize_armed = false
    @v2_contract_unknown = Atomic(Bool).new(false)
    @auth_status_supported = false

    # Plan IDs and their attachment order, grouped by session. Guarded by @pending_mutex.
    @plan_ids = {} of String => Hash(String, UInt64)
    @early_plan_sessions = Set(String).new

    # Session workspaces and child runtime. Guarded by @pending_mutex.
    @subagent_registry : SubagentRegistry
    @subagents_enabled : Bool

    # Session history positions and replays. Guarded by @pending_mutex.
    @cursor_registry : CursorRegistry?

    @terminal_auth_running = Atomic(Bool).new(false)

    private record ElicitationCompletion, typed : Protocol::CompleteElicitationParams, params : JSON::Any?

    # Kept on this connection from a valid URL offer until its completion,
    # rejection, or cancellation. Access is guarded by @pending_mutex.
    private class UrlElicitation
      getter id : String
      property? accepted : Bool = false
      property completion : ElicitationCompletion?

      def initialize(@id : String)
      end
    end

    @url_elicitations = {} of String => UrlElicitation

    # An agent request whose handler hasn't answered yet. Compared by
    # identity, so a duplicate ID can't claim another request's answer.
    private class InFlightRequest
      getter method : String
      getter session_id : String?
      property url_elicitation : UrlElicitation?
      property elicitation_parent_id : Int64?
      getter cancellation : Channel(Nil)?

      # Set (under `@pending_mutex`) once the request's terminal reply is claimed.
      property? answered : Bool = false

      def initialize(@method : String, @session_id : String?, @cancellation : Channel(Nil)? = nil, *, @typed_permission = false)
      end

      def reserve_id? : Bool
        @typed_permission || @method == Protocol::ClientMethod::ELICITATION_CREATE
      end
    end

    private class V1Terminal
      getter session_id : String
      property output_byte_limit : UInt64?
      property? visible : Bool = false
      property? releasing : Bool = false
      property? retired : Bool = false

      @output_truncated = Atomic(Bool).new(false)

      def initialize(@session_id : String, @attachment_order : UInt64?)
      end

      def output_truncated? : Bool
        @output_truncated.get
      end

      def mark_output_truncated : Nil
        @output_truncated.set(true)
      end

      def retired_by?(sessions : Array(String), order : UInt64?) : Bool
        attached = @attachment_order
        sessions.includes?(@session_id) && (!order || !attached || attached < order)
      end
    end

    private class TerminalCreationRejected < Error
      getter code : Int32

      def initialize(@code : Int32, message : String)
        super(message)
      end
    end

    # Terminal IDs belong to the creating session and this connection.
    # Keep released IDs as nil so they cannot name a later terminal.
    # Guarded by @pending_mutex.
    private DUPLICATE_TERMINAL_ID = "Terminal creation returned an existing terminal ID"

    @v1_terminals = {} of String => V1Terminal?
    @v1_terminal_creates = Set(V1Terminal).new
    @v1_closed_terminal_sessions = Set(String).new

    # Agent requests (with a non-null ID) whose handler hasn't answered yet.
    # `session_cancel` and an incoming `$/cancel_request` answer some of
    # them early by removing them; the handler's late answer is then
    # dropped. Guarded by `@pending_mutex`.
    @in_flight : Hash(Protocol::RequestId, InFlightRequest) = Hash(Protocol::RequestId, InFlightRequest).new

    # Agent methods an incoming `$/cancel_request` answers right away,
    # because they only read or wait: answering early can't hide a side
    # effect the handler still performs. Others are left to their handler.
    CANCEL_ANSWERED_EARLY = {
      Protocol::ClientMethod::SESSION_REQUEST_PERMISSION,
      Protocol::ClientMethod::ELICITATION_CREATE,
      Protocol::ClientMethod::FS_READ_TEXT_FILE,
      Protocol::ClientMethod::TERMINAL_OUTPUT,
      Protocol::ClientMethod::TERMINAL_WAIT_FOR_EXIT,
    }

    # Remote frames and deferred URL completions share one callback lane.
    @dispatch_events = Channel(Transport::IncomingFrame | ElicitationCompletion | Nil).new

    # Whether the dispatcher fiber is running.
    @dispatcher_running : Bool = false

    # Tracks consecutive dispatch errors for detecting protocol corruption.
    # Atomic because agent-request fibers record their outcome too.
    @consecutive_dispatch_errors : Atomic(Int32) = Atomic(Int32).new(0)

    # When this many messages in a row fail to dispatch, the stream is assumed
    # to be corrupt (e.g. desynchronized framing) and the client tears down the
    # connection rather than spinning forever on un-dispatchable input. The
    # counter resets to zero after any successful dispatch. An agent request
    # counts once its handler fiber has (or has failed to) send the answer.
    MAX_CONSECUTIVE_DISPATCH_ERRORS = 10

    # Set when the caller invokes `close` explicitly. Used so the dispatcher
    # does NOT fire the `on_disconnect` ("connection lost") callback on an
    # intentional shutdown — that callback is reserved for unexpected loss
    # of the transport (EOF, transport error, or protocol corruption).
    @user_closed : Bool = false

    # Constructor

    # Creates a new ACP client connected to the given transport.
    #
    # - `transport` — the transport to use for communication.
    # - `client_name` — human-readable name of the client application.
    # - `client_version` — version string of the client.
    # - `client_capabilities` — client capabilities to advertise. Default: minimal.
    # - `client_info` — full implementation metadata to send during initialization.
    def initialize(
      @transport : Transport,
      client_name : String = "acp-crystal",
      client_version : String = ACP::VERSION,
      @client_capabilities : Protocol::ClientCapabilities = Protocol::ClientCapabilities.new,
      *,
      client_info : Protocol::ClientInfo? = nil,
      @mcp_request_limit : Int32 = 32,
    )
      @client_info = client_info || Protocol::ClientInfo.new(client_name, client_version)
      @mcp_provider = McpProvider.new(@transport, @mcp_request_limit)
      @session_choices = SessionChoices.new(v2_wire?)
      @subagent_registry = SubagentRegistry.new(v2: v2_wire?)
      @subagents_enabled = v2_wire? || !@client_capabilities.subagents.nil?
      @cursor_registry = CursorRegistry.new(v2: v2_wire?) if v2_wire? || @client_capabilities.session.try(&.cursors)
      start_dispatcher
    end

    # Registers an MCP handler on this connection. Include the declaration in
    # session setup to let the Agent make requests to it.
    def register_mcp_server(name : String, *, meta : Hash(String, JSON::Any)? = nil, &handler : McpRequestHandler) : Protocol::McpServerAcp
      @mcp_provider.register(name, meta, handler)
    end

    # Retires the registration and signals cancellation to its active handlers.
    def unregister_mcp_server(server_id : Protocol::McpServerAcpId) : Bool
      @mcp_provider.release(server_id)
    end

    private def v2_wire? : Bool
      false
    end

    protected def v2_initialization_result : Protocol::V2::InitializeResult?
      @pending_mutex.synchronize { @v2_initialization_result }
    end

    # Lifecycle

    # Performs the ACP `initialize` handshake with the agent.
    #
    # Sends the client's protocol version, capabilities, and info.
    # Receives the agent's protocol version, capabilities, auth methods,
    # and info. Validates protocol version compatibility.
    #
    # Raises `VersionMismatchError` if the agent's protocol version
    # is incompatible. Raises `JsonRpcError` if the agent returns an error.
    def initialize_connection(*, meta : Hash(String, JSON::Any) | Protocol::RawJson | Nil = nil) : Protocol::InitializeResult
      ensure_state(ClientState::Created, "initialize")

      params = Protocol::InitializeParams.new(
        protocol_version: ACP::PROTOCOL_VERSION,
        client_capabilities: @client_capabilities,
        client_info: @client_info,
        meta: meta.as?(Hash(String, JSON::Any))
      )
      params.meta_raw = meta if meta.is_a?(Protocol::RawJson)
      initialize_meta = params.meta_raw

      response = send_exact_request(Protocol::AgentMethod::INITIALIZE, params)
      result = decode_typed_response(Protocol::AgentMethod::INITIALIZE, response, Protocol::InitializeResult)

      # The handshake is a negotiation: the agent returns the version it will
      # use, which may be lower than we requested. Accept any version we still
      # support; only bail when the agent picks a version outside our range
      # (e.g. a newer version we can't speak).
      unless ACP.supports_protocol_version?(result.protocol_version)
        ClientLog.error do
          "Unsupported negotiated protocol version: client supports " \
          "#{ACP::MIN_PROTOCOL_VERSION}..#{ACP::PROTOCOL_VERSION}, " \
          "agent=#{result.protocol_version}"
        end
        close
        raise VersionMismatchError.new(ACP::PROTOCOL_VERSION, result.protocol_version)
      end

      # Store negotiated state, using the version the agent selected.
      @negotiated_protocol_version = result.protocol_version
      @agent_capabilities = result.agent_capabilities
      @v1_boolean_config_supported = !!params.client_capabilities.session.try(&.config_options).try(&.boolean)
      @agent_info = result.agent_info
      @v1_initialize_result = result
      @v1_initialize_meta = initialize_meta
      @state = ClientState::Initialized

      ClientLog.info do
        agent_name = result.agent_info.try(&.name) || "unknown"
        agent_ver = result.agent_info.try(&.version) || "?"
        "Initialized with agent: #{agent_name} v#{agent_ver}"
      end

      result
    end

    # Authenticates with the agent using the specified method ID.
    #
    # This should be called after `initialize_connection` if the agent
    # reported `authMethods` in its initialize response.
    #
    # Raises `InvalidStateError` if not in the Initialized state.
    # Raises `JsonRpcError` on authentication failure.
    def authenticate(method_id : String, credentials : JSON::Any? = nil) : Nil
      # Callers of this overload discard the result, so accept any JSON payload.
      send_authenticate(Protocol::AuthenticateParams.new(method_id, credentials), Protocol::RawJson)
    end

    # Authenticates with typed parameters and returns the Agent's metadata.
    def authenticate(params : Protocol::AuthenticateParams) : Protocol::AuthenticateResult
      send_authenticate(params, Protocol::AuthenticateResult)
    end

    private def send_authenticate(params : Protocol::AuthenticateParams, result_type : T.class) : T forall T
      ensure_state(ClientState::Initialized, Protocol::AgentMethod::AUTHENTICATE)
      method_id = params.method_id

      # A terminal descriptor can never be passed to the protocol method.
      # Inspect its discriminator even if its other fields could not decode.
      method = advertised_auth_method(method_id)
      raise InvalidStateError.new("Authentication method #{method_id.inspect} was not advertised") unless method
      if (kind = method.field("type")) && !kind.null? && kind.as_s? != "agent"
        raise InvalidStateError.new("Authentication method #{method_id.inspect} requires a different flow")
      end

      unless Protocol.typed_auth_method(method).is_a?(Protocol::AuthMethod)
        raise InvalidStateError.new("Authentication method #{method_id.inspect} has an invalid descriptor")
      end

      result = send_exact_typed_request(Protocol::AgentMethod::AUTHENTICATE, params, result_type)
      ClientLog.info { "Authenticated with method: #{method_id}" }
      result
    end

    # Decoded authentication methods from the initialize handshake.
    def typed_auth_methods : Array(Protocol::AuthenticationMethod)
      @v1_initialize_result.try(&.typed_auth_methods) || [] of Protocol::AuthenticationMethod
    end

    private def advertised_auth_method(method_id : String) : Protocol::RawJson?
      return unless methods = auth_methods_raw.try(&.elements?)

      matching = methods.select { |method| method.field("id").try(&.as_s?) == method_id }
      return unless matching.size == 1

      method = matching.first
      method if Protocol::WireFrame.repeated_members(method.json, "id", "type").empty?
    rescue JSON::ParseException
      nil
    end

    # Runs an advertised terminal login, then returns a new initialized client.
    # The approval block receives the additional arguments and environment to
    # present to the user. Declining or a failed login preserves this connection.
    # Requires a ProcessTransport, terminal auth capability, and no active session.
    def authenticate_terminal(method_id : String, &approve : Protocol::TerminalAuthMethod -> Bool) : Client
      _, started = @terminal_auth_running.compare_and_set(false, true)
      raise InvalidStateError.new("Terminal authentication is already in progress") unless started

      begin
        authenticate_terminal_flow(method_id, approve)
      ensure
        @terminal_auth_running.set(false)
      end
    end

    private def authenticate_terminal_flow(method_id : String, approve : Protocol::TerminalAuthMethod -> Bool) : Client
      unless @state == ClientState::Initialized
        raise InvalidStateError.new("Terminal authentication requires an initialized connection before session setup")
      end
      unless @client_capabilities.auth.try(&.terminal?) && (process_transport = @transport.as?(ProcessTransport))
        raise InvalidStateError.new("Terminal authentication requires an advertised capability and a process transport")
      end

      method = advertised_auth_method(method_id).try { |candidate| Protocol.typed_auth_method(candidate).as?(Protocol::TerminalAuthMethod) }
      raise InvalidStateError.new("Unknown terminal authentication method #{method_id.inspect}") unless method
      raise AuthenticationError.new("Terminal authentication declined") unless approve.call(method)
      ensure_terminal_auth_state

      status = process_transport.run_terminal_authentication(method)
      raise AuthenticationError.new("Terminal authentication exited unsuccessfully") unless status.success?
      ensure_terminal_auth_state

      replacement = Client.new(process_transport.reconnect, client_capabilities: @client_capabilities,
        client_info: @client_info, mcp_request_limit: @mcp_request_limit)
      replacement.request_timeout = @request_timeout
      replacement.prompt_timeout = @prompt_timeout
      replacement.on_update = @on_update
      replacement.on_agent_request = @on_agent_request
      replacement.on_request_permission = @on_request_permission
      replacement.on_notification = @on_notification
      replacement.on_disconnect = @on_disconnect
      replacement.on_auth_status_update = @on_auth_status_update
      replacement.on_system_prompt_mode = @on_system_prompt_mode
      replacement.on_read_text_file = @on_read_text_file
      replacement.on_write_text_file = @on_write_text_file
      replacement.on_create_terminal = @on_create_terminal
      replacement.on_terminal_output = @on_terminal_output
      replacement.on_release_terminal = @on_release_terminal
      replacement.on_wait_for_terminal_exit = @on_wait_for_terminal_exit
      replacement.on_kill_terminal = @on_kill_terminal
      replacement.on_create_elicitation = @on_create_elicitation
      replacement.on_elicitation_complete = @on_elicitation_complete

      begin
        replacement.initialize_connection(meta: @v1_initialize_meta)
        ensure_terminal_auth_state
        close
      rescue ex
        replacement.close rescue nil
        raise ex
      end

      replacement
    end

    private def ensure_terminal_auth_state : Nil
      unless @state == ClientState::Initialized
        raise InvalidStateError.new("Client state changed during terminal authentication")
      end
    end

    # Ends the current authenticated state with the agent (`logout`).
    #
    # Requires the agent to advertise `agentCapabilities.auth.logout`.
    # Afterwards, new sessions that need authentication require
    # `authenticate` again, and active sessions may start failing with
    # auth errors. Local client state is left unchanged.
    #
    # Raises `InvalidStateError` if not initialized.
    # See: https://agentclientprotocol.com/protocol/v1/authentication#logging-out
    def logout(params : Protocol::LogoutParams = Protocol::LogoutParams.new) : Protocol::LogoutResult
      ensure_state(ClientState::Initialized, Protocol::AgentMethod::LOGOUT)
      unless @agent_capabilities.try(&.auth).try(&.logout?)
        raise InvalidStateError.new("The Agent did not advertise logout")
      end

      result = send_exact_typed_request(Protocol::AgentMethod::LOGOUT, params, Protocol::LogoutResult)

      ClientLog.info { "Logged out" }

      result
    end

    # Queries the Agent's draft authentication status when it advertises support.
    def auth_status(params : Protocol::AuthStatusParams = Protocol::AuthStatusParams.new) : Protocol::AuthStatusResult
      ensure_state(ClientState::Initialized, Protocol::AgentMethod::AUTH_STATUS)
      unless @agent_capabilities.try(&.auth).try(&.status)
        raise InvalidStateError.new("The Agent did not advertise auth.status")
      end

      send_exact_typed_request(Protocol::AgentMethod::AUTH_STATUS, params, Protocol::AuthStatusResult)
    end

    # Lists the Agent's configurable model providers and current routing.
    def providers_list(params : Protocol::ListProvidersParams = Protocol::ListProvidersParams.new) : Protocol::ListProvidersResult
      method = Protocol::AgentMethod::PROVIDERS_LIST
      ensure_provider_support(method)
      send_exact_typed_request(method, params, Protocol::ListProvidersResult)
    end

    # Replaces the full routing configuration for one provider.
    def providers_set(params : Protocol::SetProviderParams) : Protocol::SetProviderResult
      method = Protocol::AgentMethod::PROVIDERS_SET
      ensure_provider_support(method)
      send_exact_typed_request(method, params, Protocol::SetProviderResult)
    end

    # Disables a provider after checking that the Agent does not require it.
    def providers_disable(params : Protocol::DisableProviderParams) : Protocol::DisableProviderResult
      method = Protocol::AgentMethod::PROVIDERS_DISABLE
      ensure_provider_support(method)
      if providers_list.required?(params.provider_id)
        raise InvalidStateError.new("The Agent requires this provider")
      end
      send_exact_typed_request(method, params, Protocol::DisableProviderResult)
    end

    # Disables the specified non-mandatory provider.
    def providers_disable(provider_id : Protocol::ProviderId) : Protocol::DisableProviderResult
      providers_disable(Protocol::DisableProviderParams.new(provider_id))
    end

    private def ensure_provider_support(method : String) : Nil
      ensure_state(ClientState::Initialized, method)
      unless @agent_capabilities.try(&.providers)
        raise InvalidStateError.new("The Agent did not advertise providers")
      end
    end

    # Creates a new session with the agent.
    #
    # - `cwd` — the absolute path to the working directory.
    # - `mcp_servers` — optional list of MCP servers to connect to.
    # - `additional_directories` — extra absolute workspace roots; only pass
    #   when the agent advertises `sessionCapabilities.additionalDirectories`.
    # - `system_prompt` — system-level instructions; only pass when the agent
    #   advertises `sessionCapabilities.systemPrompt` (and `.mode.override`
    #   for an `override` prompt).
    #
    # Returns the session creation result with the session ID, modes,
    # and config options. Stores the session ID for subsequent calls.
    #
    # Raises `InvalidStateError` if not initialized.
    def session_new(
      cwd : String,
      mcp_servers : Array(JSON::Any) = [] of JSON::Any,
      *,
      additional_directories : Array(String)? = nil,
      system_prompt : Protocol::SystemPrompt? = nil,
      config_options : Array(Protocol::InitialSessionConfigOption)? = nil,
    ) : Protocol::SessionNewResult
      params = Protocol::SessionNewParams.new(cwd, mcp_servers,
        additional_directories: additional_directories, system_prompt: system_prompt, config_options: config_options)
      session_new(params)
    end

    # Creates and attaches a session with typed setup parameters.
    def session_new(params : Protocol::SessionNewParams) : Protocol::SessionNewResult
      ensure_state(ClientState::Initialized, Protocol::AgentMethod::SESSION_NEW)
      validate_session_setup(params)
      result = attach_session(Protocol::AgentMethod::SESSION_NEW, params, Protocol::SessionNewResult)

      ClientLog.info { "Session created: #{result.session_id}" }

      result
    end

    # Loads (resumes) a previous session by ID.
    #
    # - `session_id` — the session ID to load.
    # - `cwd` — optional working directory override.
    # - `additional_directories` / `system_prompt` — as for `session_new`.
    #   Send the full intended root list and the prompt the session was
    #   created with; neither is restored implicitly.
    #
    # Raises `InvalidStateError` if not initialized.
    # Raises `JsonRpcError` if the agent can't load the session.
    def session_load(
      session_id : String,
      cwd : String,
      mcp_servers : Array(JSON::Any) = [] of JSON::Any,
      *,
      additional_directories : Array(String)? = nil,
      system_prompt : Protocol::SystemPrompt? = nil,
      config_options : Array(Protocol::InitialSessionConfigOption)? = nil,
    ) : Protocol::SessionLoadResult
      params = Protocol::SessionLoadParams.new(session_id, cwd, mcp_servers,
        additional_directories: additional_directories, system_prompt: system_prompt, config_options: config_options)
      session_load(params)
    end

    # Loads an existing session and replays history with typed setup parameters.
    def session_load(params : Protocol::SessionLoadParams) : Protocol::SessionLoadResult
      ensure_state(ClientState::Initialized, Protocol::AgentMethod::SESSION_LOAD)
      unless @agent_capabilities.try(&.load_session?)
        raise InvalidStateError.new("The Agent did not advertise loadSession")
      end
      validate_session_setup(params)
      session_id = params.session_id
      result = attach_session(Protocol::AgentMethod::SESSION_LOAD, params, Protocol::SessionLoadResult, session_id)

      ClientLog.info { "Session loaded: #{session_id}" }

      result
    end

    # Lists available sessions from the agent.
    #
    # Requires the agent to advertise `sessionCapabilities.list` during
    # initialization.
    #
    # - `cwd` — optional filter: only return sessions with this working directory.
    # - `cursor` — optional pagination cursor from a previous response.
    # - `archived` — optional archive filter when the agent supports archiving.
    #
    # Returns the list result with sessions and optional next cursor.
    #
    # Raises `InvalidStateError` if not initialized.
    # See: https://agentclientprotocol.com/protocol/session-setup#listing-sessions
    def session_list(
      cwd : String? = nil,
      cursor : String? = nil,
      *,
      archived : String? = nil,
    ) : Protocol::SessionListResult
      session_list(Protocol::SessionListParams.new(cwd: cwd, cursor: cursor, archived: archived))
    end

    # Lists sessions with typed filters and optional extension metadata.
    def session_list(params : Protocol::SessionListParams) : Protocol::SessionListResult
      method = Protocol::AgentMethod::SESSION_LIST
      ensure_state(ClientState::Initialized, method)
      unless @agent_capabilities.try(&.session_capabilities).try(&.list?)
        raise InvalidStateError.new("The Agent did not advertise sessionCapabilities.list")
      end
      if (cwd = params.cwd) && !Protocol.absolute_path?(cwd)
        raise ArgumentError.new("The ACP session list directory must be absolute")
      end
      ensure_archive_support(method) if params.archived

      send_exact_typed_request(method, params, Protocol::SessionListResult)
    end

    # Previews options before creating or restoring a session.
    def session_options(params : Protocol::SessionOptionsParams) : Protocol::SessionOptionsResult
      method = Protocol::AgentMethod::SESSION_OPTIONS
      ensure_state(ClientState::Initialized, method)
      agent = @agent_capabilities
      caps = agent.try(&.session_capabilities)
      raise InvalidStateError.new("The Agent did not advertise sessionCapabilities.options") unless caps.try(&.options)
      if params.session_id && !(agent.try(&.load_session?) || caps.try(&.resume) || caps.try(&.fork))
        raise InvalidStateError.new("The Agent did not advertise session load, resume, or fork")
      end
      unless Protocol.absolute_workspace?(params.cwd, params.additional_directories)
        raise ArgumentError.new("ACP session directories must be absolute")
      end

      send_exact_typed_request(method, params, Protocol::SessionOptionsResult)
    end

    # Previews options for a new session in the given workspace.
    def session_options(cwd : String) : Protocol::SessionOptionsResult
      session_options(Protocol::SessionOptionsParams.new(cwd))
    end

    # Forks a session and makes the returned session active on this client.
    def session_fork(params : Protocol::SessionForkParams) : Protocol::SessionForkResult
      method = Protocol::AgentMethod::SESSION_FORK
      ensure_state(ClientState::Initialized, method)
      agent = @agent_capabilities
      caps = agent.try(&.session_capabilities)
      unless caps && caps.fork
        raise InvalidStateError.new("The Agent did not advertise sessionCapabilities.fork")
      end
      validate_session_setup(params)

      attach_session(method, params, Protocol::SessionForkResult)
    end

    # Forks a source session into the given working directory.
    def session_fork(session_id : String, cwd : String, *, cursor_id : String? = nil) : Protocol::SessionForkResult
      session_fork(Protocol::SessionForkParams.new(session_id, cwd, cursor_id: cursor_id))
    end

    # Queries a session without attaching to it. Requires draft status support.
    def session_status(session_id : String, *, meta : Hash(String, JSON::Any)? = nil) : Protocol::SessionStatusResult
      session_status(Protocol::SessionStatusParams.new(session_id, meta))
    end

    # Queries a session with typed parameters and optional extension metadata.
    def session_status(params : Protocol::SessionStatusParams) : Protocol::SessionStatusResult
      method = Protocol::AgentMethod::SESSION_STATUS
      ensure_state(ClientState::Initialized, method)
      unless @agent_capabilities.try(&.session_capabilities).try(&.status)
        raise InvalidStateError.new("The Agent did not advertise sessionCapabilities.status")
      end

      send_exact_typed_request(method, params, Protocol::SessionStatusResult)
    end

    # Sets the title of a session and returns the title the Agent stored.
    def session_set_title(session_id : String, title : String, *, meta : Hash(String, JSON::Any)? = nil) : Protocol::SetSessionTitleResult
      session_set_title(Protocol::SetSessionTitleParams.new(session_id, title, meta))
    end

    # Sets a session title with optional extension metadata.
    def session_set_title(params : Protocol::SetSessionTitleParams) : Protocol::SetSessionTitleResult
      method = Protocol::AgentMethod::SESSION_SET_TITLE
      ensure_state(ClientState::Initialized, method)
      unless @agent_capabilities.try(&.session_capabilities).try(&.title)
        raise InvalidStateError.new("The Agent did not advertise sessionCapabilities.title")
      end

      send_exact_typed_request(method, params, Protocol::SetSessionTitleResult)
    end

    # Closes and archives the session while preserving its saved history.
    def session_archive(session_id : String, *, meta : Hash(String, JSON::Any)? = nil) : Protocol::SessionArchiveResult
      session_archive(Protocol::SessionArchiveParams.new(session_id, meta))
    end

    # Archives a session with optional extension metadata.
    def session_archive(params : Protocol::SessionArchiveParams) : Protocol::SessionArchiveResult
      method = Protocol::AgentMethod::SESSION_ARCHIVE
      ensure_archive_support(method)
      send_exact_typed_request(method, params, Protocol::SessionArchiveResult)
    end

    # Restores the session to default list results without attaching to it.
    def session_unarchive(session_id : String, *, meta : Hash(String, JSON::Any)? = nil) : Protocol::SessionUnarchiveResult
      session_unarchive(Protocol::SessionUnarchiveParams.new(session_id, meta))
    end

    # Restores a session to default listing with optional extension metadata.
    def session_unarchive(params : Protocol::SessionUnarchiveParams) : Protocol::SessionUnarchiveResult
      method = Protocol::AgentMethod::SESSION_UNARCHIVE
      ensure_archive_support(method)
      send_exact_typed_request(method, params, Protocol::SessionUnarchiveResult)
    end

    private def ensure_archive_support(method : String) : Nil
      ensure_state(ClientState::Initialized, method)
      unless @agent_capabilities.try(&.session_capabilities).try(&.archive)
        raise InvalidStateError.new("The Agent did not advertise sessionCapabilities.archive")
      end
    end

    private def validate_session_setup(params : Protocol::SessionNewParams | Protocol::SessionLoadParams |
                                                Protocol::SessionResumeParams | Protocol::SessionForkParams) : Nil
      directories = params.additional_directories
      unless Protocol.absolute_workspace?(params.cwd, directories)
        raise ArgumentError.new("ACP session directories must be absolute")
      end

      caps = @agent_capabilities.try(&.session_capabilities)
      if directories && !caps.try(&.additional_directories?)
        raise InvalidStateError.new("The Agent did not advertise additionalDirectories")
      end
      if prompt = params.system_prompt
        support = caps.try(&.system_prompt) || raise InvalidStateError.new("The Agent did not advertise systemPrompt")
        unless support.supports_mode?(prompt.mode, @on_system_prompt_mode)
          raise InvalidStateError.new("The Agent did not advertise systemPrompt #{prompt.mode.inspect}")
        end
        if prompt.content.empty? || !prompt.content.all?(Protocol::TextContentBlock)
          raise ArgumentError.new("ACP system prompts require one or more text content blocks")
        end
      end
      if config_options = params.config_options
        validate_initial_config_options(config_options)
      end
      if servers = params.mcp_servers_raw
        # Wide numbers in opaque extension fields must not hide invalid
        # transport, command or name fields from the legacy shape checks.
        routing_view = servers.to_json_any? || Protocol::WireFrame.new(servers.json).project_for_routing
        validate_session_mcp_servers(routing_view.as_a)
      end
    end

    private def validate_session_mcp_servers(servers : Array(JSON::Any)) : Nil
      caps = @agent_capabilities.try(&.mcp_capabilities)
      servers.each do |server|
        fields = server.as_h? || raise ArgumentError.new("ACP MCP servers must be objects")
        type = fields["type"]?
        unless type.nil? || type.raw.nil? || type.as_s?
          raise ArgumentError.new("ACP MCP transport type must be a string")
        end

        transport = type.try(&.as_s?) || "stdio"
        next unless transport.in?("stdio", "http", "sse")

        unless fields["name"]?.try(&.as_s?)
          raise ArgumentError.new("ACP MCP servers require a string name")
        end
        if transport == "stdio"
          command = fields["command"]?.try(&.as_s?)
          unless command && Protocol.absolute_path?(command)
            raise ArgumentError.new("ACP MCP stdio commands must be absolute")
          end
          unless mcp_list(fields, "args").all?(&.as_s?)
            raise ArgumentError.new("ACP MCP args must contain strings")
          end
          validate_mcp_named_values(fields, "env")
        else
          supported = transport == "http" ? caps.try(&.http?) : caps.try(&.sse?)
          raise InvalidStateError.new("The Agent did not advertise MCP #{transport.upcase}") unless supported

          validate_mcp_url(fields["url"]?.try(&.as_s?))
          validate_mcp_named_values(fields, "headers")
        end
      end
    end

    private def mcp_list(fields : Hash(String, JSON::Any), key : String) : Array(JSON::Any)
      value = fields[key]? || raise ArgumentError.new("ACP MCP servers require #{key}")
      return [] of JSON::Any if value.raw.nil?

      value.as_a? || raise ArgumentError.new("ACP MCP #{key} must be an array")
    end

    private def validate_mcp_named_values(fields : Hash(String, JSON::Any), key : String) : Nil
      unless mcp_list(fields, key).all? { |entry| (pair = entry.as_h?) && pair["name"]?.try(&.as_s?) && pair["value"]?.try(&.as_s?) }
        raise ArgumentError.new("ACP MCP #{key} entries require string names and values")
      end
    end

    private def validate_mcp_url(value : String?) : Nil
      if value && valid_uri_text?(value)
        uri = URI.parse(value)
        port = uri.port
        if uri.scheme.try(&.downcase).in?("http", "https") && valid_uri_text?(uri.host.to_s) &&
           (!port || (0..65535).includes?(port))
          return
        end
      end
      raise ArgumentError.new("ACP MCP HTTP and SSE servers require an absolute HTTP(S) URL")
    rescue URI::Error | OverflowError
      raise ArgumentError.new("ACP MCP HTTP and SSE servers require an absolute HTTP(S) URL")
    end

    private def valid_uri_text?(value : String) : Bool
      !value.empty? && value.each_byte.none? { |byte| byte <= 32 || byte == 127 }
    end

    private def validate_initial_config_options(values : Array(Protocol::InitialSessionConfigOption)) : Nil
      unless @agent_capabilities.try(&.session_capabilities).try(&.options)
        raise InvalidStateError.new("The Agent did not advertise sessionCapabilities.options")
      end
      Protocol.validate_initial_config_options(values)
      if values.any? { |option| option.value_type == "boolean" } && !@client_capabilities.session.try(&.config_options).try(&.boolean)
        raise InvalidStateError.new("The Client did not advertise boolean config options")
      end
    end

    # Resumes an existing session by ID without replaying conversation history.
    #
    # Unlike `session/load`, the agent will NOT emit `session/update`
    # notifications to replay prior turns — it just restores context,
    # reconnects to the requested MCP servers, and returns once the
    # session is ready to continue.
    #
    # Requires the agent to advertise `sessionCapabilities.resume` during
    # initialization.
    #
    # Returns the resume result, which MAY include initial mode/config
    # state if the agent supports those features.
    #
    # `additional_directories` / `system_prompt` work as for `session_load`.
    #
    # Raises `InvalidStateError` if not initialized.
    # Raises `JsonRpcError` if the agent can't resume the session.
    # See: https://agentclientprotocol.com/protocol/session-setup#resuming-sessions
    def session_resume(
      session_id : String,
      cwd : String,
      mcp_servers : Array(JSON::Any) = [] of JSON::Any,
      *,
      additional_directories : Array(String)? = nil,
      system_prompt : Protocol::SystemPrompt? = nil,
      config_options : Array(Protocol::InitialSessionConfigOption)? = nil,
    ) : Protocol::SessionResumeResult
      params = Protocol::SessionResumeParams.new(session_id, cwd, mcp_servers,
        additional_directories: additional_directories, system_prompt: system_prompt, config_options: config_options)
      session_resume(params)
    end

    # Resumes an existing session with typed setup parameters.
    def session_resume(params : Protocol::SessionResumeParams) : Protocol::SessionResumeResult
      ensure_state(ClientState::Initialized, Protocol::AgentMethod::SESSION_RESUME)
      unless @agent_capabilities.try(&.session_capabilities).try(&.resume?)
        raise InvalidStateError.new("The Agent did not advertise sessionCapabilities.resume")
      end
      validate_session_setup(params)
      session_id = params.session_id
      result = attach_session(Protocol::AgentMethod::SESSION_RESUME, params, Protocol::SessionResumeResult, session_id)

      ClientLog.info { "Session resumed: #{session_id}" }

      result
    end

    # Closes an active session, asking the agent to cancel any ongoing
    # work and release resources tied to the session.
    #
    # Requires the agent to advertise `sessionCapabilities.close` during
    # initialization.
    #
    # If `session_id` is nil the active session is closed. After a
    # successful close the client transitions back to the Initialized
    # state so a new session can be created or another session resumed.
    #
    # Raises `InvalidStateError` if not initialized.
    # Raises `NoActiveSessionError` if no `session_id` is given and no
    # session is active.
    # See: https://agentclientprotocol.com/protocol/session-setup#closing-active-sessions
    def session_close(session_id : String? = nil) : Protocol::SessionCloseResult
      ensure_state(ClientState::Initialized, "session/close")

      sid = session_id || @session_id
      raise NoActiveSessionError.new unless sid

      session_close(Protocol::SessionCloseParams.new(sid))
    end

    # Closes a session with typed parameters and optional extension metadata.
    def session_close(params : Protocol::SessionCloseParams) : Protocol::SessionCloseResult
      method = Protocol::AgentMethod::SESSION_CLOSE
      ensure_state(ClientState::Initialized, method)
      unless @agent_capabilities.try(&.session_capabilities).try(&.close?)
        raise InvalidStateError.new("The Agent did not advertise sessionCapabilities.close")
      end

      result = send_session_retirement_request(method, params, Protocol::SessionCloseResult)

      ClientLog.info { "Session closed: #{params.session_id}" }

      result
    end

    # Removes a session from the agent's session history, so it no longer
    # appears in `session/list` results.
    #
    # Requires the agent to advertise `sessionCapabilities.delete`.
    # A `-32002` (resource not found) answer counts as success, as the spec
    # recommends. What happens to an active session is up to the agent, so
    # the client's cached session state is left alone (see `forget_session`).
    #
    # Raises `InvalidStateError` if not initialized.
    # See: https://agentclientprotocol.com/protocol/v1/session-delete
    def session_delete(session_id : String) : Protocol::SessionDeleteResult
      session_delete(Protocol::SessionDeleteParams.new(session_id))
    end

    # Deletes a saved session with optional extension metadata.
    def session_delete(params : Protocol::SessionDeleteParams) : Protocol::SessionDeleteResult
      method = Protocol::AgentMethod::SESSION_DELETE
      ensure_state(ClientState::Initialized, method)
      unless @agent_capabilities.try(&.session_capabilities).try(&.delete?)
        raise InvalidStateError.new("The Agent did not advertise sessionCapabilities.delete")
      end

      result = send_session_retirement_request(method, params, Protocol::SessionDeleteResult)

      ClientLog.info { "Session deleted: #{params.session_id}" }

      result
    end

    # Drops cached runtime for `session_id`. If this is the default session,
    # the client returns to the Initialized state. This is a local operation.
    #
    # Use this when a session ends by some route other than a successful
    # `session/close`: the agent doesn't support `session/close`, the caller
    # skipped the remote call, or the remote call failed. Without it the
    # client keeps reporting a dead session as active, and a
    # `session_prompt` / `session_cancel` that omits an explicit ID silently
    # targets it instead of raising `NoActiveSessionError`.
    #
    # Returns true if this cleared the default session.
    def forget_session(session_id : String) : Bool
      @pending_mutex.synchronize do
        @plan_ids.delete(session_id)
        @early_plan_sessions.delete(session_id)
        @session_choices.drop(session_id)
        retire_v1_terminals(session_id) unless v2_wire?
        @subagent_registry.forget_runtime(session_id)
        forget_active_session(session_id)
      end
    end

    private def forget_active_session(session_id : String) : Bool
      return false unless @session_id == session_id

      @session_id = nil
      # Only step back to Initialized from an active session; never resurrect
      # a client the caller has already closed.
      @state = ClientState::Initialized if @state == ClientState::SessionActive
      true
    end

    # Sends a prompt to the agent in the active session.
    #
    # - `prompt` — an array of content blocks forming the prompt.
    # - `session_id` — optional session ID override (uses active session if nil).
    #
    # This is a blocking call that waits for the agent to finish
    # processing the prompt. While waiting, `session/update` notifications
    # will be dispatched to the `on_update` callback.
    #
    # Returns the stop reason and any token usage reported by the agent.
    #
    # Raises `NoActiveSessionError` if no session is active.
    def session_prompt(
      prompt : Array(Protocol::ContentBlock),
      session_id : String? = nil,
    ) : Protocol::SessionPromptResult
      sid = session_id || @session_id
      raise NoActiveSessionError.new unless sid

      session_prompt(Protocol::SessionPromptParams.new(sid, prompt))
    end

    # Sends typed prompt parameters with optional exact extension metadata.
    def session_prompt(params : Protocol::SessionPromptParams) : Protocol::SessionPromptResult
      raise InvalidStateError.new("ACP initialization is required") if @state.created?

      caps = @agent_capabilities.try(&.prompt_capabilities)
      params.prompt.each do |block|
        case block.type
        when "image"
          raise InvalidStateError.new("The Agent did not advertise image prompts") unless caps.try(&.image?)
        when "audio"
          raise InvalidStateError.new("The Agent did not advertise audio prompts") unless caps.try(&.audio?)
        when "resource"
          raise InvalidStateError.new("The Agent did not advertise embedded context") unless caps.try(&.embedded_context?)
        end
      end

      # Use a longer timeout for prompts since they can take a while.
      send_exact_typed_request(Protocol::AgentMethod::SESSION_PROMPT, params, Protocol::SessionPromptResult, timeout: @prompt_timeout)
    end

    # Convenience: sends a simple text prompt.
    #
    # - `text` — the text content to send as a prompt.
    # - `session_id` — optional session ID override.
    def session_prompt_text(
      text : String,
      session_id : String? = nil,
    ) : Protocol::SessionPromptResult
      blocks = [Protocol::TextContentBlock.new(text).as(Protocol::ContentBlock)]
      session_prompt(blocks, session_id)
    end

    # Sends a `session/cancel` notification to abort the current
    # operation in the active session.
    #
    # - `session_id` — optional session ID override.
    #
    # This is a fire-and-forget notification (no response expected).
    #
    # Per the spec the Client MUST answer every pending
    # `session/request_permission` of the session with the `cancelled`
    # outcome, so any permission handler still running for it has its
    # request answered here; whatever that handler later returns is dropped.
    def session_cancel(session_id : String? = nil) : Nil
      sid = session_id || @session_id
      raise NoActiveSessionError.new unless sid

      session_cancel(Protocol::SessionCancelParams.new(sid))
    end

    # Cancels a session with typed parameters and optional extension metadata.
    def session_cancel(params : Protocol::SessionCancelParams) : Nil
      send_notification(Protocol::AgentMethod::SESSION_CANCEL, params)
      ClientLog.info { "Sent cancel for session: #{params.session_id}" }
    end

    # The effective state of an announced child session, if subagents are enabled.
    def subagent(session_id : String) : SubagentSession?
      @pending_mutex.synchronize { @subagent_registry.snapshot(session_id) }
    end

    # Child sessions announced under this parent, when subagents are enabled.
    def subagents(parent_id : String) : Array(SubagentSession)
      @pending_mutex.synchronize { @subagent_registry.children(parent_id) }
    end

    # Effective working directory and additional roots for a session, or nil
    # when its workspace is unknown. ACP v1 roots are confirmed by session
    # setup replies. Child sessions can inherit roots from their parent.
    # Use this with your application's workspace policy in request handlers.
    def session_workspace(session_id : String) : SessionWorkspace?
      @pending_mutex.synchronize { @subagent_registry.workspace(session_id) }
    end

    # Returns an announced history cursor scoped to one session.
    def session_cursor(session_id : String, cursor_id : String) : SessionCursor?
      @pending_mutex.synchronize { @cursor_registry.try(&.cursor(session_id, cursor_id)) }
    end

    # Returns the stored cursor snapshots for a session.
    def session_cursors(session_id : String) : Array(SessionCursor)
      @pending_mutex.synchronize { @cursor_registry.try(&.cursors(session_id)) || [] of SessionCursor }
    end

    # Changes the mode for the active session.
    #
    # - `mode_id` — the mode ID to switch to.
    # - `session_id` — optional session ID override.
    def session_set_mode(mode_id : String, session_id : String? = nil) : Nil
      sid = session_id || @session_id
      raise NoActiveSessionError.new unless sid

      session_set_mode(Protocol::SessionSetModeParams.new(sid, mode_id))
    end

    # Changes the session mode and returns the Agent's acknowledgement.
    def session_set_mode(params : Protocol::SessionSetModeParams) : Protocol::SessionSetModeResult
      result = send_choice_request(Protocol::AgentMethod::SESSION_SET_MODE, params, Protocol::SessionSetModeResult)
      ClientLog.info { "Mode set to: #{params.mode_id}" }
      result
    end

    # Changes a configuration option for the active session.
    #
    # - `config_id` — the ID of the configuration option to change.
    # - `value` — the new value: a value ID for a `select` option, a Bool
    #   for a `boolean` option (sent with `type: "boolean"`).
    # - `session_id` — optional session ID override.
    #
    # Returns the full set of configuration options and their current values.
    # See: https://agentclientprotocol.com/protocol/session-config-options#from-the-client
    def session_set_config_option(
      config_id : String,
      value : String | Bool,
      session_id : String? = nil,
    ) : Protocol::SessionSetConfigOptionResult
      sid = session_id || @session_id
      raise NoActiveSessionError.new unless sid

      session_set_config_option(Protocol::SessionSetConfigOptionParams.new(sid, config_id, value))
    end

    # Changes a configuration option with typed parameters and extension metadata.
    def session_set_config_option(params : Protocol::SessionSetConfigOptionParams) : Protocol::SessionSetConfigOptionResult
      result = send_choice_request(Protocol::AgentMethod::SESSION_SET_CONFIG_OPTION, params, Protocol::SessionSetConfigOptionResult)

      ClientLog.info { "Config option '#{params.config_id}' set to '#{params.value}'" }

      result
    end

    # Extension Methods
    # Extension methods provide a way to add custom functionality while
    # maintaining protocol compatibility. Method names are prefixed with
    # `_` on the wire automatically.
    # See: https://agentclientprotocol.com/protocol/extensibility

    # Sends a custom extension request to the agent and waits for a response.
    #
    # - `method` — the custom method name (WITHOUT the `_` prefix).
    # - `params` — the request parameters as raw JSON.
    # - `timeout` — optional timeout override (nil = use default).
    #
    # Returns the raw JSON response from the agent.
    #
    # Example:
    #   ```
    # result = client.ext_method("my_custom_method", JSON.parse(%({"key": "value"})))
    #   ```
    def ext_method(method : String, params : JSON::Any = JSON::Any.new(nil), timeout : Float64? = @request_timeout) : JSON::Any
      wire_method = Protocol::ExtensionMethod.add_prefix(method)
      send_request_raw(wire_method, params, timeout: timeout)
    end

    # Sends a custom extension notification to the agent (fire-and-forget).
    #
    # - `method` — the custom method name (WITHOUT the `_` prefix).
    # - `params` — the notification parameters as raw JSON.
    #
    # Example:
    #   ```
    # client.ext_notification("my_custom_event", JSON.parse(%({"status": "ok"})))
    #   ```
    def ext_notification(method : String, params : JSON::Any = JSON::Any.new(nil)) : Nil
      wire_method = Protocol::ExtensionMethod.add_prefix(method)
      send_notification_raw(wire_method, params)
    end

    # Closes the client, stopping the dispatcher and closing the transport.
    def close : Nil
      return if @state == ClientState::Closed
      @user_closed = true
      @state = ClientState::Closed

      ClientLog.info { "Closing client" }

      # Cut off all pending requests; their callers raise ConnectionClosedError.
      drain_pending_requests

      # Detach the callback lane and unblock the transport receiver.
      @dispatch_events.close
      @transport.close

      @dispatcher_running = false
    end

    # Returns true if the client has been closed.
    def closed? : Bool
      @state == ClientState::Closed
    end

    # Returns true if a session is currently active.
    def session_active? : Bool
      @state == ClientState::SessionActive && @session_id != nil
    end

    # Low-Level API

    # Sends a JSON-RPC request and waits for the response.
    #
    # - `method` — the RPC method name.
    # - `params` — the request parameters (JSON::Serializable).
    # - `timeout` — optional timeout in seconds (nil = no timeout).
    #
    # Returns the `result` field from the response as JSON::Any.
    # Raises `JsonRpcError` if the response contains an error.
    # Raises `RequestTimeoutError` if the request times out.
    # Raises `ConnectionClosedError` if the transport is closed.
    def send_request(
      method : String,
      params : JSON::Serializable,
      timeout : Float64? = @request_timeout,
    ) : JSON::Any
      message_builder = ->(id : Int64) { Protocol.build_request(id, method, params) }
      response_result(send_and_await_response(method, message_builder, timeout), method)
    end

    # Decodes from original JSON for wide results and requests that need exact values.
    protected def send_typed_request(method : String, params : JSON::Serializable, type : T.class,
                                     *, timeout : Float64? = @request_timeout, exact_response : Bool = false) : T forall T
      message_builder = ->(id : Int64) { Protocol.build_request(id, method, params) }
      response = send_and_await_response(method, message_builder, timeout,
        check_fork_cursor: method == Protocol::AgentMethod::SESSION_FORK, exact_response: exact_response)
      decode_typed_response(method, response, type)
    end

    # Close and delete are idempotent when the Agent reports a missing session.
    protected def send_session_retirement_request(method : String, params : JSON::Serializable, type : T.class) : T forall T
      response = send_exact_request(method, params)
      return T.new if missing_session_response?(response)

      decode_typed_response(method, response, type)
    end

    private def decode_typed_response(method : String, response : PendingResponse, type : T.class) : T forall T
      if response.is_a?(Protocol::WireFrame) && !Protocol::WireFrame.field(response.json, "error")
        return decode_result_json(type, Protocol::WireFrame.field(response.json, "result") || "null", method)
      end
      decode_result_json(type, Protocol::WireFrame.encode(response_result(response, method)), method)
    end

    # Sends a JSON-RPC notification (no response expected).
    #
    # - `method` — the notification method name.
    # - `params` — the notification parameters.
    def send_notification(method : String, params : JSON::Serializable) : Nil
      raise ConnectionClosedError.new if closed?

      raw = Protocol::RawJson.from_json(Protocol::WireFrame.encode(params))
      projection = raw.to_json_any?
      routing_view = projection || Protocol::WireFrame.new(raw.json).project_for_routing
      message = Protocol.build_notification_raw(method, routing_view)
      message["params"] = routing_view if routing_view.raw.nil?
      unless projection && Protocol::WireFrame.encode(projection) == raw.json
        repeated = Protocol::WireFrame.repeated_members(raw.json, "sessionId", "requestId")
        if repeated.includes?("sessionId") || (method == Protocol::ProtocolMethod::CANCEL_REQUEST && repeated.includes?("requestId"))
          raise ArgumentError.new("ACP notification requires unambiguous routing fields")
        end
        wire_frame = frame_with_exact_params(message, raw, require_exact: true)
      end
      send_client_notification(method, message, wire_frame)
      ClientLog.debug { "Sent notification method=#{method}" }
    end

    # Sends a JSON-RPC request with raw JSON::Any params and waits for the response.
    #
    # - `method` — the RPC method name.
    # - `params` — the request parameters as raw JSON::Any.
    # - `timeout` — optional timeout in seconds (nil = no timeout).
    #
    # Returns the `result` field from the response as JSON::Any.
    # Raises `JsonRpcError` if the response contains an error.
    # Raises `RequestTimeoutError` if the request times out.
    # Raises `ConnectionClosedError` if the transport is closed.
    def send_request_raw(
      method : String,
      params : JSON::Any,
      timeout : Float64? = @request_timeout,
    ) : JSON::Any
      # Snapshot raw v1 offers and workspaces before queuing the write.
      if !v2_wire? && method.in?(Protocol::AgentMethod::INITIALIZE,
           Protocol::AgentMethod::SESSION_NEW, Protocol::AgentMethod::SESSION_LOAD,
           Protocol::AgentMethod::SESSION_RESUME, Protocol::AgentMethod::SESSION_FORK,
           Protocol::AgentMethod::SESSION_CLOSE, Protocol::AgentMethod::SESSION_ARCHIVE)
        params = JSON.parse(Protocol::WireFrame.encode(params))
      end
      message_builder = ->(id : Int64) { Protocol.build_request_raw(id, method, params) }
      response_result(send_and_await_response(method, message_builder, timeout), method)
    end

    # Sends a JSON-RPC notification with raw JSON::Any params (no response expected).
    #
    # - `method` — the notification method name.
    # - `params` — the notification parameters as raw JSON::Any.
    def send_notification_raw(method : String, params : JSON::Any) : Nil
      raise ConnectionClosedError.new if closed?

      message = Protocol.build_notification_raw(method, params)
      send_client_notification(method, message)

      ClientLog.debug { "Sent raw notification method=#{method}" }
    end

    # Sends `$/cancel_request` asking the agent to cancel one of our
    # outstanding requests. The agent may ignore it; it still answers the
    # request, normally with a `-32800` (`JsonRpcError#request_cancelled?`)
    # error, which the waiting caller then receives. A request that times
    # out is cancelled this way automatically. To cancel a prompt turn, use
    # `session_cancel` instead.
    # See: https://agentclientprotocol.com/protocol/v1/cancellation
    def cancel_request(request_id : Protocol::RequestId) : Nil
      cancel_request(Protocol::CancelRequestParams.new(request_id))
    end

    # Sends a request cancellation notification with typed extension metadata.
    def cancel_request(params : Protocol::CancelRequestParams) : Nil
      send_notification(Protocol::ProtocolMethod::CANCEL_REQUEST, params)
    end

    # Responds to an agent-initiated request.
    #
    # - `id` — the request ID from the agent's request; nil answers a request
    #   whose ID was null (`"id": null` on the wire).
    # - `result` — the result to send back.
    def respond_to_agent(id : Protocol::RequestId?, result : JSON::Any) : Nil
      raise ConnectionClosedError.new if closed?

      message = Protocol.build_response_raw(id, result)
      write_client_message(message)

      ClientLog.debug { "Sent response to agent request id=#{id}" }
    end

    # Responds to an agent-initiated request with an error.
    #
    # - `id` — the request ID from the agent's request; nil sends
    #   `"id": null`, as JSON-RPC 2.0 §5 requires when the request's ID was
    #   null or could not be read.
    # - `code` — the JSON-RPC error code.
    # - `error_message` — human-readable error description.
    # - `data` — optional structured value carrying additional information
    #   about the error (JSON-RPC 2.0 §5.1). Omitted from the wire when nil.
    def respond_to_agent_error(
      id : Protocol::RequestId?,
      code : Int32,
      error_message : String,
      data : JSON::Any? = nil,
    ) : Nil
      raise ConnectionClosedError.new if closed?

      message = Protocol.build_error_response(id, code, error_message, data)
      write_client_message(message)

      ClientLog.debug { "Sent error response to agent request id=#{id} code=#{code}" }
    end

    # Private Methods

    protected def send_choice_request(method : String, params : JSON::Serializable, type : T.class) : T forall T
      response = send_exact_request(method, params, validate_choice: true)
      decode_typed_response(method, response, type)
    end

    # Commits attachment before dispatching later frames such as archive.
    private def attach_session(method : String, params : JSON::Serializable, type : T.class, session_id : String? = nil) : T forall T
      send_cached_request(method, params, type) do |attached, wire|
        attached_id = attached.is_a?(Protocol::SessionNewResult) ? attached.session_id : session_id
        if attached_id && !closed?
          @known_session_ids.add(attached_id)
          @session_id = attached_id
          @session_choices.replace(attached_id, wire, reattach: !session_id.nil?)
          @state = ClientState::SessionActive
        end
      end
    end

    # Applies an internal cache update in wire order after a result decodes.
    private def send_cached_request(method : String, params : JSON::Serializable, type : T.class, &apply : T, String -> Nil) : T forall T
      decoded = nil
      observe = ->(payload : String) do
        begin
          result = T.from_json(payload)
          apply.call(result, payload)
          decoded = result
        rescue JSON::Error
          # Leave the cache alone. The waiting caller reports the decoding error.
        end
        nil
      end

      response = send_exact_request(method, params, on_result: observe)
      cached_result = decoded
      return cached_result if cached_result

      decode_typed_response(method, response, type)
    end

    protected def send_exact_typed_request(method : String, params : JSON::Serializable, type : T.class, *, timeout : Float64? = @request_timeout) : T forall T
      decode_typed_response(method, send_exact_request(method, params, timeout: timeout), type)
    end

    private def send_exact_request(method : String, params : JSON::Serializable, *, timeout : Float64? = @request_timeout,
                                   on_result : (String -> Nil)? = nil,
                                   on_response : (PendingResponse -> Nil)? = nil,
                                   validate_choice : Bool = false) : PendingResponse
      raw = Protocol::RawJson.from_json(Protocol::WireFrame.encode(params))
      projection = raw.to_json_any?
      wire_params = raw unless projection && Protocol::WireFrame.encode(projection) == raw.json
      if wire_params && SESSION_SETUP_METHODS.includes?(method) && !Protocol::WireFrame.unique_members?(raw.json)
        raise ArgumentError.new("ACP session setup requires unique JSON member names")
      end
      if wire_params && validate_choice && !Protocol::WireFrame.repeated_members(raw.json, "sessionId", "modeId", "configId", "type", "value", "_meta").empty?
        raise ArgumentError.new("ACP session choice requires unambiguous request fields")
      end
      routing_view = projection || Protocol::WireFrame.new(raw.json).project_for_routing
      if validate_choice && !projection && (value = raw.field("value"))
        # A routing placeholder must never turn a wide choice into a boolean.
        routing_view.as_h["value"] = value.to_json_any? || JSON::Any.new(nil)
      end
      builder = ->(id : Int64) { Protocol.build_request_raw(id, method, routing_view) }
      send_and_await_response(method, builder, timeout, on_result: on_result, on_response: on_response,
        check_fork_cursor: method == Protocol::AgentMethod::SESSION_FORK, validate_choice: validate_choice, exact_response: true,
        wire_params: wire_params, require_exact_params: true)
    end

    private def frame_with_exact_params(message : Hash(String, JSON::Any), params : Protocol::RawJson, *, require_exact : Bool) : Protocol::WireFrame
      envelope = JSON.build do |json|
        json.max_nesting = 512
        json.object do
          message.each do |key, value|
            if key == "params"
              json.field(key, params)
            else
              json.field(key, value)
            end
          end
        end
      end
      Protocol::WireFrame.new(envelope, exact_params: true, require_exact: require_exact)
    end

    # Core implementation for sending a JSON-RPC request and awaiting
    # its response. Both `send_request` and `send_request_raw` delegate
    # to this method, differing only in how they build the message.
    #
    # - `method` — the RPC method name (used for logging and error messages).
    # - `message_builder` — a proc that receives the request ID and returns
    #   the serialized message hash ready for transport.
    # - `timeout` — optional timeout in seconds (nil = no timeout).
    # - `on_result` — internal cache update from a successful result's JSON.
    # - `on_response` — internal observer for a correlated response envelope.
    # - `validate_choice` — checks advertised choices just before a setter is written.
    # - `wire_params` — exact params to send alongside a separate JSON::Any routing view.
    # - `require_exact_params` — refuses transports that cannot preserve wire params.
    #
    # Returns the correlated response envelope.
    # Raises `RequestTimeoutError` if the request times out.
    # Raises `ConnectionClosedError` if the transport is closed.
    private def send_and_await_response(
      method : String,
      message_builder : Int64 -> Hash(String, JSON::Any),
      timeout : Float64? = @request_timeout,
      *,
      on_result : (String -> Nil)? = nil,
      on_response : (PendingResponse -> Nil)? = nil,
      check_fork_cursor : Bool = false,
      validate_choice : Bool = false,
      exact_response : Bool = false,
      before_send : (-> Nil)? = nil,
      wire_params : Protocol::RawJson? = nil,
      require_exact_params : Bool = false,
    ) : PendingResponse
      raise ConnectionClosedError.new if closed?

      # A local conversion failure must not leave a pending request or send
      # an operation that the caller believes failed before reaching the Agent.
      timeout_span = timeout.try { |seconds| request_timeout_span(seconds) }

      # Generate a unique ID and build the frame before registering it.
      # Serialization can fail without leaving a request or setup pending.
      response_channel = Channel(PendingResponse).new(1)

      id = @pending_mutex.synchronize do
        raise ConnectionClosedError.new if @disconnected
        current_id = @next_id
        @next_id += 1
        current_id
      end
      id_str = id.to_s
      message = message_builder.call(id)
      if wire_params
        wire_frame = frame_with_exact_params(message, wire_params, require_exact: require_exact_params)
      end
      params = message["params"]?.try(&.as_h?)
      mcp_servers = mcp_declarations(method, params)
      plan = request_plan(method, params)
      pending = register_request(id_str, plan, response_channel, on_result, on_response,
        check_fork_cursor, exact_response)
      begin
        write_request(id_str, plan, pending, message, wire_frame, before_send, mcp_servers, validate_choice)
      rescue ex
        rollback_request(id, id_str, plan)
        raise ex
      end

      ClientLog.debug { "Sent request id=#{id} method=#{method}" }

      # Wait for the response with optional timeout.
      begin
        if timeout && timeout_span
          receive_with_timeout(response_channel, timeout, timeout_span, id)
        else
          response_channel.receive
        end
      rescue Channel::ClosedError
        # `drain_pending_requests` closed it: the connection is gone.
        raise ConnectionClosedError.new("#{@user_closed ? "Client closed" : "Connection lost"} while waiting for response to #{method}")
      end
    end

    # Snapshot the routing decisions once. Session state itself must still
    # be checked at registration and again at the transport write boundary.
    private record RequestPlan,
      method : String,
      params : Hash(String, JSON::Any)?,
      closing_session : String?,
      close_on_missing : Bool,
      creating_session : String?,
      fork_source : String?,
      loading_session : String?,
      changes_choice : Bool,
      session_setup : Bool,
      entity_cancel : Bool do
      def initializing? : Bool
        method == Protocol::AgentMethod::INITIALIZE
      end

      def arm_at_write? : Bool
        initializing? || session_setup || !!closing_session || changes_choice || entity_cancel
      end
    end

    private def request_plan(method : String, params : Hash(String, JSON::Any)?) : RequestPlan
      session_id = params.try(&.["sessionId"]?).try(&.as_s?)
      close_on_missing = method == Protocol::AgentMethod::SESSION_CLOSE ||
                         (v2_wire? && method == Protocol::AgentMethod::SESSION_DELETE)
      closing_session = session_id if close_on_missing || method == Protocol::AgentMethod::SESSION_ARCHIVE
      fork_source = session_id if method == Protocol::AgentMethod::SESSION_FORK
      creating_session = method if fork_source || method == Protocol::AgentMethod::SESSION_NEW
      loading_session = session_id if !v2_wire? && method == Protocol::AgentMethod::SESSION_LOAD

      RequestPlan.new(method, params, closing_session, close_on_missing, creating_session, fork_source,
        loading_session, @session_choices.change_method?(method), SESSION_SETUP_METHODS.includes?(method),
        @subagent_registry.entity_cancel?(method))
    end

    private def register_request(id : String, plan : RequestPlan, channel : Channel(PendingResponse),
                                 on_result : (String -> Nil)?, on_response : (PendingResponse -> Nil)?,
                                 check_fork_cursor : Bool, exact_response : Bool) : PendingRequest
      resource_offer = v1_resource_offer(plan.params) if plan.initializing? && !v2_wire?
      @pending_mutex.synchronize do
        raise ConnectionClosedError.new if @disconnected
        check_v2_request_order(plan.initializing?) if v2_wire?
        grant = fork_cursor_grant(plan.params) if check_fork_cursor
        begin
          @session_choices.start_attachment(id, plan.method, plan.params)
          reserve_cursor_replay(id, plan.method, plan.params)
          @subagent_registry.request_sent(id, plan.method, plan.params)
        rescue ex
          @session_choices.finish_attachment(id)
          @cursor_registry.try(&.finish_replay(id))
          raise ex
        end
        if plan.initializing? && v2_wire?
          @initialize_request = id
          @v2_initialize_armed = false
        end
        @pending[id] = PendingRequest.new(channel, plan.closing_session, plan.close_on_missing,
          plan.creating_session, plan.fork_source, grant, on_result, on_response,
          armed: !(v2_wire? || plan.arm_at_write?), exact_response: exact_response, v1_resource_offer: resource_offer)
      end
    end

    private def write_request(id : String, plan : RequestPlan, pending : PendingRequest,
                              message : Hash(String, JSON::Any), wire_frame : Protocol::WireFrame?,
                              before_send : (-> Nil)?, mcp_servers : Array(String)?, validate_choice : Bool) : Nil
      if pending.armed && !wire_frame && !pending.fork_cursor && !before_send && !mcp_servers
        @transport.send(message)
        return
      end

      preflight = -> do
        if v2_wire? && plan.initializing?
          arm_initialization(id)
        else
          refresh_fork_grant(id, plan.params) if pending.fork_cursor
          before_send.try(&.call)
          @mcp_provider.publish(mcp_servers) if mcp_servers
          arm_request(id, plan, validate_choice) unless pending.armed
        end
      end
      if wire_frame
        @transport.send_wire(wire_frame, &preflight)
      else
        @transport.send_checked(message, &preflight)
      end
    end

    private def arm_initialization(id : String) : Nil
      @pending_mutex.synchronize do
        raise ConnectionClosedError.new if @disconnected
        @pending[id] = @pending[id].copy_with(armed: true)
        @v2_initialize_armed = true
      end
    end

    # Re-read the pending entry here so a refreshed fork grant is retained.
    private def arm_request(id : String, plan : RequestPlan, validate_choice : Bool) : Nil
      @pending_mutex.synchronize do
        raise ConnectionClosedError.new if @disconnected
        if plan.changes_choice
          @session_choices.start_change(id, plan.method, plan.params, validate: validate_choice,
            allow_boolean: v2_wire? || @v1_boolean_config_supported)
        end
        @subagent_registry.check_entity_cancel(plan.method, plan.params) if plan.entity_cancel
        @session_lifecycle_order += 1 if plan.session_setup || plan.closing_session
        mark_setup_written(id, plan.loading_session) if plan.session_setup
        retirement_order = @session_lifecycle_order if plan.closing_session
        pending = @pending[id]
        if pending.v1_resource_offer
          @v1_initialize_write_order += 1
          pending = pending.copy_with(v1_initialize_order: @v1_initialize_write_order)
        end
        @pending[id] = pending.copy_with(armed: true, retirement_order: retirement_order)
        @v2_request_sent = true if v2_wire?
      end
    end

    private def mark_setup_written(id : String, loading_session : String?) : Nil
      @cursor_registry.try(&.replay_written(id))
      @session_choices.attachment_written(id)
      @subagent_registry.root_setup_written(id, @session_lifecycle_order)
      @suggestion_loads[id] = loading_session if loading_session && @suggestion_content_types
    end

    private def rollback_request(id : Int64, key : String, plan : RequestPlan) : Nil
      cancelled = @pending_mutex.synchronize do
        pending = @pending.delete(key)
        @session_choices.finish_attachment(key)
        @session_choices.finish_change(key)
        @initialize_request = nil if @initialize_request == key
        @suggestion_loads.delete(key)
        @subagent_registry.request_finished(key, &->discard_session_replay(String))
        settle_early_plan_sessions if plan.creating_session
        @cursor_registry.try(&.finish_replay(key))
        claim_request_elicitations(id) if pending && v2_wire?
      end
      queue_cancelled_session_inputs(cancelled)
    end

    # Runs under the pending mutex so initialization and ordinary requests
    # cannot both reserve the next write.
    private def check_v2_request_order(initialize : Bool) : Nil
      raise ConnectionClosedError.new if @disconnected || @v2_contract_unknown.get

      if @initialize_request
        raise InvalidStateError.new("ACP v2 initialization is in progress")
      end

      if initialize
        if @v2_request_sent || @v2_request_operations > 0 || !@pending.empty?
          raise InvalidStateError.new("ACP v2 initialization must precede other requests")
        end
      elsif !@v2_initialization_result
        raise InvalidStateError.new("ACP v2 initialization is required")
      end
    end

    # Only session setup can publish an MCP registration to the Agent.
    private def mcp_declarations(method : String, params : Hash(String, JSON::Any)?) : Array(String)?
      return unless SESSION_SETUP_METHODS.includes?(method)
      return unless servers = params.try(&.["mcpServers"]?).try(&.as_a?)

      ids = servers.compact_map do |entry|
        next unless (fields = entry.as_h?) && fields["type"]?.try(&.as_s?) == "acp"

        unless fields["name"]?.try(&.as_s?) && (id = fields["serverId"]?.try(&.as_s?))
          raise ArgumentError.new("ACP MCP declarations require a name and server ID")
        end
        id
      end
      return if ids.empty?

      unless @pending_mutex.synchronize { @mcp_acp_supported }
        raise InvalidStateError.new("The Agent did not advertise MCP over ACP")
      end
      ids
    end

    # Rechecks the cursor once the transport is ready to write the request.
    private def refresh_fork_grant(request_id : String, params : Hash(String, JSON::Any)?) : Nil
      @pending_mutex.synchronize do
        pending = @pending[request_id]? || raise ConnectionClosedError.new("Fork request is no longer pending")
        @pending[request_id] = pending.copy_with(fork_cursor: fork_cursor_grant(params))
      end
    end

    # Runs under the pending-request mutex, immediately before registration.
    private def fork_cursor_grant(params : Hash(String, JSON::Any)?) : ForkCursorGrant?
      return unless params && (value = params["cursorId"]?) && !value.raw.nil?

      cursor_id = value.as_s? || raise ArgumentError.new("ACP fork cursor IDs must be strings")
      session_id = params["sessionId"]?.try(&.as_s?) || raise ArgumentError.new("ACP fork requires a source session ID")
      revision = @cursor_registry.try(&.fork_revision(session_id, cursor_id))
      unless revision
        raise InvalidStateError.new("Cursor #{cursor_id.inspect} does not currently permit forking session #{session_id.inspect}")
      end
      {session_id, cursor_id, revision}
    end

    private def response_result(raw_response : PendingResponse, method : String) : JSON::Any
      raise raw_response if raw_response.is_a?(ProtocolError)

      if raw_response.is_a?(Protocol::WireFrame)
        if error_json = Protocol::WireFrame.field(raw_response.json, "error")
          error = Protocol::RawJson.from_json(error_json)
          raise JsonRpcError.from_wire(error) if error.object?
          raise JsonRpcError.new(JsonRpcError::INTERNAL_ERROR, error.as_s? || "Unknown error")
        end
        raise ProtocolError.new("Response to '#{method}' contains a number outside the range of JSON::Any")
      end

      # Check for errors in the response.
      if error = raw_response["error"]?
        if error.raw.is_a?(Hash)
          raise JsonRpcError.from_json_any(error)
        else
          raise JsonRpcError.new(
            JsonRpcError::INTERNAL_ERROR,
            error.as_s? || "Unknown error"
          )
        end
      end

      # Return the result.
      raw_response["result"]? || JSON::Any.new(nil)
    end

    # Checks child session permissions before sending a notification. Direct
    # session cancellation also claims and resolves pending user input.
    private def send_client_notification(method : String, message : Hash(String, JSON::Any), wire_frame : Protocol::WireFrame? = nil) : Nil
      sid = message["params"]?.try(&.as_h?).try(&.["sessionId"]?).try(&.as_s?)
      cancel = method == Protocol::AgentMethod::SESSION_CANCEL
      @pending_mutex.synchronize { check_session_notification(method, sid, cancel) }
      pending = nil
      if sid || wire_frame
        preflight = -> do
          @pending_mutex.synchronize do
            check_session_notification(method, sid, cancel)
            if sid && cancel && !v2_wire?
              pending = claim_session_inputs([sid], elicitations: @subagents_enabled)
            end
          end
          nil
        end
        if wire_frame
          @transport.send_wire(wire_frame, &preflight)
        else
          @transport.send_checked(message, &preflight)
        end
      else
        write_client_message(message)
      end
    ensure
      if claimed = pending
        answer_cancelled_session_inputs(claimed)
      end
    end

    private def check_session_notification(method : String, session_id : String?, cancel : Bool) : Nil
      raise ConnectionClosedError.new if @disconnected || (v2_wire? && @v2_contract_unknown.get)
      if session_id && @subagent_registry.child?(session_id)
        unless cancel && @subagent_registry.cancel?(session_id)
          raise InvalidStateError.new("#{method} is unavailable for child session #{session_id.inspect}")
        end
      end
    end

    private def write_client_message(message : Hash(String, JSON::Any)) : Nil
      if v2_wire?
        @transport.send_checked(message) do
          raise ConnectionClosedError.new if @v2_contract_unknown.get
        end
      else
        @transport.send(message)
      end
    end

    # Deserializes an agent `result` payload into the expected protocol type.
    #
    # A misbehaving agent can return a result that does not match the ACP
    # schema — a missing `sessionId`, a number where a string belongs, or no
    # `result` member at all (JSON-RPC 2.0 §5 requires exactly one of
    # `result` / `error`). `JSON::Serializable` signals that with a
    # `JSON::SerializableError`, which would otherwise escape a public
    # `Client` method and break the library's contract that everything it
    # raises is an `ACP::Error`. Translate it into `ProtocolError`, keeping
    # the original as the cause.
    private def decode_result_json(type : T.class, json : String, method : String) : T forall T
      T.from_json(json)
    rescue ex : JSON::ParseException
      raise ProtocolError.new(
        "Agent returned a malformed result for '#{method}': #{ex.message}",
        ex
      )
    end

    # Closes every pending request channel and clears the pending map, so
    # each waiting caller raises `ConnectionClosedError`, and refuses new
    # requests from then on. Used during close and disconnect to unblock
    # callers. (A fake JSON-RPC error here would pose as an answer from the
    # agent.)
    private def drain_pending_requests(*, abort_mcp_writes : Bool = false) : Nil
      @mcp_provider.close(abort_writes: abort_mcp_writes)
      @pending_mutex.synchronize do
        @disconnected = true
        @pending.each_value(&.response.close)
        @pending.clear
        @in_flight.reject! do |_id, request|
          if signal = request.cancellation
            signal.close
            request.answered = true
            true
          else
            false
          end
        end
        @late_session_retirements.clear
        @v1_terminals.clear
        @v1_terminal_creates.clear
        @v1_closed_terminal_sessions.clear
        @url_elicitations.each_value(&.completion=(nil))
        @url_elicitations.clear
        @initialize_request = nil
        @known_session_ids.clear
        @session_choices.clear
        @suggestion_loads.clear
        @plan_ids.clear
        @early_plan_sessions.clear
        @subagent_registry.clear
        @cursor_registry.try(&.clear)
      end
    end

    # Ensures the client is in the expected state before performing
    # an operation. Raises `InvalidStateError` if not.
    private def ensure_state(expected : ClientState, operation : String) : Nil
      return if @state == expected

      # Allow session operations when session is active and we expected initialized.
      if expected == ClientState::Initialized && @state == ClientState::SessionActive
        return
      end

      raise InvalidStateError.new(
        "Cannot perform '#{operation}' in state #{@state}. Expected: #{expected}."
      )
    end

    private def request_timeout_span(seconds : Float64) : Time::Span
      unless seconds.finite? && seconds >= 0
        raise ArgumentError.new("Request timeout must be finite and nonnegative")
      end
      seconds.seconds
    rescue OverflowError
      raise ArgumentError.new("Request timeout exceeds the supported duration")
    end

    # Waits for a response on the given channel with a timeout.
    private def receive_with_timeout(
      channel : Channel(PendingResponse),
      timeout_seconds : Float64,
      timeout_span : Time::Span,
      request_id : Int64,
    ) : PendingResponse
      select
      when response = channel.receive
        response
      when timeout(timeout_span)
        # Clean up the pending entry. If it is already gone, the response was
        # delivered (or the channel closed) after the timer fired: use that.
        initialization = false
        cancelled = nil
        removed = @pending_mutex.synchronize do
          id = request_id.to_s
          pending = @pending.delete(id)
          if pending
            cancelled = claim_request_elicitations(request_id) if v2_wire?
            @session_choices.expire_attachment(id)
            @session_choices.expire_change(id)
            track_late_retirement(id, pending)
            @subagent_registry.request_timed_out(id, &->discard_session_replay(String))
            settle_early_plan_sessions if pending.creating_session
            initialization = v2_wire? && @initialize_request == id
            @v2_contract_unknown.set(true) if initialization
          end
          # The Agent may still send history after a local timeout. Keep
          # staging cursors until the wire replay or response ends.
          pending
        end
        return channel.receive unless removed
        # Nobody waits for the answer any more: tell the agent it can stop.
        unless initialization
          begin
            cancel_request(request_id)
          rescue ex
            ClientLog.debug { "Could not send $/cancel_request for id=#{request_id}: #{ex.message}" }
          end
        end
        queue_cancelled_session_inputs(cancelled)
        raise RequestTimeoutError.new(request_id, timeout_seconds)
      end
    end

    private def track_late_retirement(id : String, pending : PendingRequest) : Nil
      return unless (session_id = pending.closing_session) && (order = pending.retirement_order)

      @session_choices.retirement_timed_out(session_id) if retirement_applies?(session_id, order)
      @late_session_retirements[id] = LateSessionRetirement.new(session_id, order, pending.close_on_missing)
      @late_session_retirements.shift if @late_session_retirements.size > MAX_LATE_SESSION_RETIREMENTS
    end

    # Dispatcher

    # Starts the background dispatcher fiber that reads messages from
    # the transport and routes them to the appropriate handler.
    private def start_dispatcher
      return if @dispatcher_running
      @dispatcher_running = true

      spawn(name: "acp-client-receiver") { receive_dispatch_frames }
      spawn(name: "acp-client-dispatcher") { dispatcher_loop }
    end

    private def receive_dispatch_frames : Nil
      while @dispatcher_running && !@transport.closed?
        break unless frame = @transport.receive_frame
        @dispatch_events.send(frame)
      end
    rescue Channel::ClosedError
      # The client detached the dispatcher.
    rescue ex
      ClientLog.error { "Error receiving ACP frames: #{ex.message}" }
    ensure
      begin
        @dispatch_events.send(nil)
      rescue Channel::ClosedError
        # The dispatcher is already stopped.
      end
    end

    # The main dispatcher loop. Reads messages from the transport and
    # classifies them as responses, agent requests, or notifications.
    private def dispatcher_loop
      loop do
        break unless @dispatcher_running
        break unless frame = @dispatch_events.receive?

        begin
          # An agent request's outcome is recorded by its handler fiber.
          handling_request = case frame
                             in Protocol::WireFrame then dispatch_message(frame.project_for_routing, frame)
                             in JSON::Any           then dispatch_message(frame)
                             in ElicitationCompletion
                               deliver_elicitation_completion(frame) unless v2_wire? && @v2_contract_unknown.get
                               next
                             end
          @consecutive_dispatch_errors.set(0) unless handling_request
        rescue ex
          record_dispatch_failure(ex)
        end
      end

      @dispatcher_running = false
      @dispatch_events.close

      # Notify pending requests that the connection is lost.
      drain_pending_requests(abort_mcp_writes: true)

      # Invoke the disconnect callback if set — but only for an UNEXPECTED loss
      # of the transport. When the caller asked for `close`, the dispatcher
      # exits too, and firing "connection lost" there would be a spurious
      # signal (it could, e.g., trigger reconnect logic on a clean shutdown).
      if !@user_closed && (cb = @on_disconnect)
        begin
          cb.call
        rescue ex
          ClientLog.error { "Error in disconnect callback: #{ex.message}" }
        end
      end
    end

    # Counts a failed dispatch and tears the connection down once
    # `MAX_CONSECUTIVE_DISPATCH_ERRORS` failures happened in a row.
    private def record_dispatch_failure(ex : Exception) : Nil
      count = @consecutive_dispatch_errors.add(1) + 1
      ClientLog.error { "Error dispatching message (#{count} consecutive): #{ex.message}" }
      return if count < MAX_CONSECUTIVE_DISPATCH_ERRORS

      # The input stream looks corrupt — continuing to read it would just
      # spin. This is an UNEXPECTED loss of the stream, so we tear the
      # connection down WITHOUT going through the public `close` (which
      # would mark it as an intentional shutdown): we leave `@user_closed`
      # false and let the dispatcher's post-loop cleanup drain pending
      # requests and fire the `on_disconnect` callback.
      ClientLog.error { "Reached #{MAX_CONSECUTIVE_DISPATCH_ERRORS} consecutive dispatch errors, possible protocol corruption; closing connection" }
      @state = ClientState::Closed
      @dispatcher_running = false
      @dispatch_events.close
      @transport.close
    end

    # Routes a single incoming message to the appropriate handler. Returns
    # true for an agent request, whose handler fiber records the outcome.
    private def dispatch_message(msg : JSON::Any, wire_frame : Protocol::WireFrame? = nil) : Bool
      return false if v2_wire? && @v2_contract_unknown.get

      # Every JSON-RPC 2.0 message is an object. ACP does not use batch
      # (array) requests, so a top-level array — or a bare number, string,
      # bool, or null — is not routable. Probing it for "id"/"method" would
      # raise, so answer it with a single -32600 (JSON-RPC 2.0 §5/§6, as the
      # ACP Rust SDK does) and move on without counting it as corruption.
      unless obj = msg.as_h?
        ClientLog.warn { "Rejecting non-object JSON-RPC frame" }
        reject_invalid_request
        return false
      end

      kind = Protocol.classify_message(msg)
      ambiguous_id = kind.request? && wire_frame && !Protocol::WireFrame.repeated_members(wire_frame.json, "id").empty?
      if obj["method"]?.try(&.as_s?) == Protocol::ClientMethod::MCP_MESSAGE
        if ambiguous_id
          @mcp_provider.reject_invalid_envelope
        elsif obj.has_key?("id")
          handle_mcp_request(msg, wire_frame)
        end
        return false
      end
      if ambiguous_id
        reject_invalid_request("Ambiguous JSON-RPC request id")
        return false
      end

      if v2_wire? && obj["jsonrpc"]?.try(&.as_s?) != "2.0"
        if kind == Protocol::MessageKind::Response
          handle_response(msg, wire_frame, initialization_only: true)
        else
          reject_invalid_request("ACP v2 requires JSON-RPC 2.0")
        end
        return false
      end

      if v2_wire? && kind != Protocol::MessageKind::Response && !v2_initialization_result
        if kind == Protocol::MessageKind::Request
          respond_to_agent_error(agent_request_id(msg), JsonRpcError::INVALID_REQUEST, "ACP v2 initialization is required")
        end
        return false
      end

      case kind
      when Protocol::MessageKind::Request
        if v2_wire? && obj["id"].raw.nil?
          reject_invalid_request("ACP v2 request IDs must be strings or integers")
          return false
        end
        # `session/update` is only ever a notification in ACP; some JSON-RPC
        # serializers write `"id": null` on notifications, so don't turn
        # those into a -32601 answer and lose the update.
        if obj["id"].raw.nil? && obj["method"].as_s == Protocol::AgentMethod::SESSION_UPDATE
          handle_notification(msg, wire_frame)
        else
          return handle_agent_request(msg, wire_frame)
        end
      when Protocol::MessageKind::Response
        handle_response(msg, wire_frame)
      when Protocol::MessageKind::Notification
        if obj["method"]?.try(&.as_s?)
          handle_notification(msg, wire_frame)
        elsif obj.has_key?("method") || !(obj.has_key?("result") || obj.has_key?("error"))
          # Neither a call nor a response (`{}`, a non-string method): an
          # Invalid Request. An id-less response has nothing to answer.
          ClientLog.warn { "Rejecting JSON-RPC object that is neither a request nor a response" }
          reject_invalid_request
        else
          ClientLog.warn { "Ignoring response without a JSON-RPC id" }
        end
      end
      false
    end

    # Retains the Agent's string or integer ID without numeric coercion.
    private def agent_request_id(msg : JSON::Any) : Protocol::RequestId?
      if value = msg["id"]?
        value.as_i64? || value.as_s?
      end
    end

    # Handles the binding's request direction without blocking the dispatcher.
    private def handle_mcp_request(msg : JSON::Any, frame : Protocol::WireFrame?) : Nil
      unless msg["jsonrpc"]?.try(&.as_s?) == "2.0" && (id = agent_request_id(msg))
        return @mcp_provider.reject_invalid_envelope
      end

      params = frame.try(&.params_json)
      params ||= Protocol::WireFrame.field(frame.json, "params") if frame
      collision = @pending_mutex.synchronize { @in_flight.has_key?(id) }
      @mcp_provider.receive(id, params || Protocol::WireFrame.encode(msg["params"]?), collision: collision)
    end

    # Answers an incoming value we could not read as a JSON-RPC message with
    # -32600, `"id": null` (JSON-RPC 2.0 §5: the id MUST be null when it
    # could not be detected).
    private def reject_invalid_request(detail : String? = nil) : Nil
      respond_to_agent_error(nil, JsonRpcError::INVALID_REQUEST, "Invalid request",
        detail.try { |d| JSON::Any.new(d) })
    rescue ex : TransportError
      # The link is going away; the dispatcher notices on its next read.
      ClientLog.debug { "Could not answer an invalid frame: #{ex.message}" }
    end

    # The routing projection and exact bytes must always describe the same
    # outcome. Invalid outcomes are stripped before any cache sees them.
    private record Reply,
      id : Int64,
      key : String,
      message : JSON::Any,
      frame : Protocol::WireFrame?,
      error : ProtocolError? do
      def payload(exact : Bool) : PendingResponse
        if failure = error
          return failure
        end
        if wire = frame
          return wire if exact || message["error"]? || wire.wide_response?
        end
        message
      end
    end

    private def parse_reply(msg : JSON::Any, frame : Protocol::WireFrame?) : Reply?
      # Never coerce a floating-point or ambiguous ID to a pending integer.
      unless id = msg["id"]?.try(&.as_i64?)
        ClientLog.warn { "Ignoring response without a usable integer JSON-RPC id" }
        return
      end

      repeated = frame.try { |wire| Protocol::WireFrame.repeated_members(wire.json, *Protocol::WireFrame::RESPONSE_FIELDS) }
      if repeated.try(&.includes?("id"))
        ClientLog.warn { "Ignoring response with an ambiguous JSON-RPC id" }
        return
      end
      if malformed = response_outcome_error(msg, frame, repeated)
        return Reply.new(id, id.to_s, without_response_outcome(msg), nil, malformed)
      end
      Reply.new(id, id.to_s, msg, frame, nil)
    end

    # Claim a response exactly once under the mutex. Deliver it outside the
    # mutex so a blocked write cannot prevent other requests from completing.
    private def handle_response(msg : JSON::Any, wire_frame : Protocol::WireFrame? = nil, *, initialization_only : Bool = false) : Nil
      incoming = parse_reply(msg, wire_frame)
      return unless incoming

      cancelled_inputs = nil
      cancelled_elicitations = nil
      observed_reply = false
      delivery = @pending_mutex.synchronize do
        id = incoming.key
        initializing = v2_wire? && @initialize_request == id
        waiting = @pending[id]?
        next unless accepts_reply?(waiting, initializing, initialization_only)

        observed_reply = @session_choices.change_pending?(id)
        reply = check_session_header(incoming, waiting, observed_reply)
        finish_reply_tracking(reply, observed_reply)
        if request = @pending.delete(id)
          cancelled_elicitations = claim_request_elicitations(reply.id) if v2_wire?
          response = complete_request(request, reply, initializing)
          if session_id = request.closing_session
            cancelled_inputs = finish_retirement(reply.message, session_id, request.retirement_order, request.close_on_missing)
          end
          {request.response, response}
        elsif retirement = @late_session_retirements.delete(id)
          observed_reply = true
          cancelled_inputs = finish_retirement(reply.message, retirement.session_id, retirement.write_order,
            retirement.close_on_missing, late: true)
          nil
        else
          observed_reply = true if finish_late_resume(reply)
          nil
        end
      end

      if delivery
        deliver_response(*delivery, cancelled_inputs)
      else
        queue_cancelled_session_inputs(cancelled_inputs)
        ClientLog.warn { "Received response for unknown request id=#{incoming.key}" } unless observed_reply
      end
    ensure
      queue_cancelled_session_inputs(cancelled_elicitations)
    end

    private def deliver_response(channel : Channel(PendingResponse), response : PendingResponse,
                                 cancelled_inputs : Hash(Protocol::RequestId, InFlightRequest)?) : Nil
      begin
        answer_cancelled_session_inputs(cancelled_inputs) if cancelled_inputs
      ensure
        # The request was already removed from @pending. Always wake its caller.
        channel.send(response)
      end
    end

    # The following completion helpers run under the pending-request mutex.
    private def accepts_reply?(waiting : PendingRequest?, initializing : Bool, initialization_only : Bool) : Bool
      return false if initialization_only && !initializing
      return false if initializing && !@v2_initialize_armed
      # A timed-out request can still have an outstanding cache update.
      waiting.nil? || waiting.armed
    end

    private def check_session_header(reply : Reply, waiting : PendingRequest?, choice : Bool) : Reply
      return reply if reply.error || v2_wire? || !waiting || valid_response_header?(reply.message)
      return reply unless choice || waiting.closing_session || @subagent_registry.setup_pending?(reply.key)

      failure = ProtocolError.new("Invalid JSON-RPC header in ACP v1 session lifecycle reply")
      reply.copy_with(message: without_response_outcome(reply.message), frame: nil, error: failure)
    end

    private def finish_reply_tracking(reply : Reply, choice : Bool) : Nil
      valid = valid_response_header?(reply.message)
      frame = reply.frame
      wide = frame if valid && frame.try(&.wide_response?)
      @cursor_registry.try(&.finish_replay(reply.key, (reply.message if valid), wide))
      @session_choices.finish_attachment(reply.key)
      if choice
        # Late replies have no pending channel but still carry cache updates.
        result = Protocol::WireFrame.result_json(reply.message, frame) if valid
        @session_choices.finish_change(reply.key, result)
      end
      @suggestion_loads.delete(reply.key)
    end

    private def complete_request(request : PendingRequest, reply : Reply, initializing : Bool) : PendingResponse
      msg, frame = reply.message, reply.frame
      response = reply.payload(request.exact_response)
      if (grant = request.fork_cursor) && response_error_code(msg) == JsonRpcError::INVALID_PARAMS
        @cursor_registry.try(&.reject_fork(*grant))
      end
      if (offer = request.v1_resource_offer) && !reply.error
        response = observe_v1_initialize_response(msg, frame, offer, request.v1_initialize_order) || response
      end
      if error = created_session_response_error(request.creating_session, request.fork_source, msg, frame)
        response = error
        @subagent_registry.request_finished(reply.key, &->discard_session_replay(String))
      else
        retired = @subagent_registry.retired_setup?(reply.key)
        @subagent_registry.request_finished(reply.key, msg, frame, &->discard_session_replay(String))
        request.on_response.try(&.call(initializing && frame ? frame : response))
        observe_result(request, reply) unless retired || response.is_a?(ProtocolError)
      end
      settle_early_plan_sessions if request.creating_session
      response
    end

    private def observe_result(request : PendingRequest, reply : Reply) : Nil
      return unless observer = request.on_result
      if result = Protocol::WireFrame.result_json(reply.message, reply.frame)
        observer.call(result)
      end
    end

    private def finish_retirement(msg : JSON::Any, session_id : String, order : UInt64?, close_on_missing : Bool,
                                  *, late : Bool = false) : Hash(Protocol::RequestId, InFlightRequest)?
      if closes_session?(msg, close_on_missing)
        if (closed = apply_retirement(session_id, order)) && !v2_wire?
          return claim_session_inputs(closed, elicitations: true)
        end
      elsif late && valid_response_header?(msg) && retirement_applies?(session_id, order) && response_error_code(msg)
        @session_choices.retirement_failed(session_id)
      end
      nil
    end

    private def finish_late_resume(reply : Reply) : Bool
      rejected = !response_error_code(reply.message).nil?
      resumed = @subagent_registry.finish_late_resume(reply.key, reply.message, reply.frame,
        rejected: rejected, &->discard_session_replay(String))
      return false unless resumed

      session_id, result = resumed
      apply_session_choices(session_id, result, reattach: true) if result
      true
    end

    private def without_response_outcome(response : JSON::Any) : JSON::Any
      envelope = response.as_h.dup
      envelope.delete("result")
      envelope.delete("error")
      JSON::Any.new(envelope)
    end

    private def response_outcome_error(msg : JSON::Any, frame : Protocol::WireFrame?, repeated : Set(String)?) : ProtocolError?
      if repeated && !repeated.empty?
        return ProtocolError.new("Ambiguous JSON-RPC response fields: #{repeated.join(", ")}")
      end

      error = msg["error"]?
      if msg["result"]?.nil? == error.nil?
        return ProtocolError.new("JSON-RPC response must contain exactly one of result or error")
      end

      if error && frame && (wire = Protocol::WireFrame.field(frame.json, "error"))
        repeated_error = Protocol::WireFrame.repeated_members(wire, "code", "message")
        unless repeated_error.empty?
          ProtocolError.new("Ambiguous JSON-RPC error fields: #{repeated_error.join(", ")}")
        end
      end
    end

    # Checks newly allocated IDs before the workspace or capability cache can change.
    private def created_session_response_error(method : String?, source : String?, msg : JSON::Any, frame : Protocol::WireFrame?) : ProtocolError?
      return unless method && !msg["error"]?

      if frame && (payload = Protocol::WireFrame.result_json(msg, frame))
        unless Protocol::WireFrame.repeated_members(payload, "sessionId").empty?
          return ProtocolError.new("Ambiguous sessionId in the Agent's #{method} result")
        end
      end
      return unless id = msg["result"]?.try(&.as_h?).try(&.["sessionId"]?).try(&.as_s?)

      if id == source
        ProtocolError.new("The Agent returned the source session ID for session/fork")
      elsif @known_session_ids.includes?(id) || @subagent_registry.known_session?(id)
        ProtocolError.new("The Agent returned an existing session ID for #{method}")
      end
    end

    private def retirement_applies?(session_id : String, order : UInt64?) : Bool
      attached = @subagent_registry.attachment_order(session_id)
      !order || !attached || attached < order
    end

    protected def apply_session_choices(session_id : String, result : String, *, reattach : Bool) : Nil
      @session_choices.replace(session_id, result, reattach: reattach)
      @late_session_retirements.each_value do |retirement|
        if retirement.session_id == session_id && retirement_applies?(session_id, retirement.write_order)
          @session_choices.retirement_timed_out(session_id)
        end
      end
    end

    private def apply_retirement(session_id : String, order : UInt64?) : Array(String)?
      retire_v1_terminals(session_id, order) unless v2_wire?
      unless retirement_applies?(session_id, order)
        if v2_wire? && order
          @subagent_registry.discard_old_entity_grants(session_id, order)
          @subagent_registry.runtime_session_ids(session_id).each { |sid| retire_plan_ids(sid, order) }
        end
        return
      end

      closed_sessions = @subagent_registry.close_runtime(session_id, order, &->discard_session_replay(String))
      closed_sessions.each do |sid|
        retire_plan_ids(sid, order)
        @session_choices.drop(sid)
      end
      forget_active_session(session_id)
      closed_sessions
    end

    # Drops uncommitted replay state for a setup the runtime registry has retired.
    # The caller holds the pending mutex.
    private def discard_session_replay(request_id : String) : Nil
      @cursor_registry.try(&.finish_replay(request_id))
      @session_choices.finish_attachment(request_id)
    end

    # The caller holds @pending_mutex. A late close retires its own attachment.
    private def retire_v1_terminals(session_id : String, order : UInt64? = nil) : Nil
      affected = @subagent_registry.runtime_session_ids(session_id)
      unless @subagent_registry.runtime_attachment_order(session_id)
        @v1_closed_terminal_sessions.add(session_id)
      end
      @v1_terminal_creates.each do |terminal|
        terminal.retired = true if terminal.retired_by?(affected, order)
      end
      @v1_terminals.transform_values! do |terminal|
        terminal unless terminal.try(&.retired_by?(affected, order))
      end
    end

    private def valid_response_header?(response : JSON::Any) : Bool
      response["jsonrpc"]?.try(&.as_s?) == "2.0"
    end

    # Close, archive, and v2 delete retire the attachment they were sent for.
    private def closes_session?(response : JSON::Any, close_on_missing : Bool) : Bool
      return false unless valid_response_header?(response)

      if response["error"]?
        close_on_missing && missing_session_response?(response)
      else
        # These result objects have only optional metadata.
        !!response["result"]?.try(&.as_h?)
      end
    end

    private def missing_session_response?(response : PendingResponse) : Bool
      message = response.is_a?(Protocol::WireFrame) ? response.project_for_routing : response
      message.is_a?(JSON::Any) && response_error_code(message) == JsonRpcError::RESOURCE_NOT_FOUND
    end

    private def response_error_code(response : JSON::Any) : Int32?
      return unless response["jsonrpc"]?.try(&.as_s?) == "2.0" && !response["result"]?
      return unless (error = response["error"]?.try(&.as_h?)) && error["message"]?.try(&.as_s?)

      JsonRpcError.int32_code(error["code"]?.try(&.as_i64?))
    end

    # Runs under the pending-request mutex before releasing the initialize waiter.
    private def observe_v1_initialize_response(msg : JSON::Any, frame : Protocol::WireFrame?,
                                               resource_offer : V1ResourceMethods, write_order : UInt64) : ProtocolError?
      unless valid_response_header?(msg)
        return ProtocolError.new("Invalid JSON-RPC header in ACP v1 initialize reply")
      end
      return unless result = Protocol::WireFrame.result_json(msg, frame)
      unless Protocol::WireFrame.repeated_members(result, "protocolVersion").empty?
        return ProtocolError.new("Ambiguous protocolVersion in ACP v1 initialize result")
      end

      typed = decode_result_json(Protocol::InitializeResult, result, Protocol::AgentMethod::INITIALIZE)
      if ACP.supports_protocol_version?(typed.protocol_version) && write_order > @v1_initialize_applied_order
        @v1_initialize_applied_order = write_order
        @v1_resource_methods = resource_offer
        @mcp_acp_supported = typed.agent_capabilities.mcp_capabilities.try(&.acp?) || false
        @auth_status_supported = !typed.agent_capabilities.auth.try(&.status).nil?
        prompt = typed.agent_capabilities.prompt_capabilities
        @suggestion_content_types = @client_capabilities.session.try(&.prompt_suggestions).try &.content_types(
          image: prompt.try(&.image?) || false, audio: prompt.try(&.audio?) || false,
          embedded_context: prompt.try(&.embedded_context?) || false)
      end
      nil
    rescue ex : ProtocolError
      ex
    end

    private def v1_resource_offer(params : Hash(String, JSON::Any)?) : V1ResourceMethods
      capabilities = params.try(&.["clientCapabilities"]?).try(&.as_h?)
      files = capabilities.try(&.["fs"]?).try(&.as_h?)
      offered = V1ResourceMethods::None
      offered |= V1ResourceMethods::ReadTextFile if files.try(&.["readTextFile"]?).try(&.as_bool?)
      offered |= V1ResourceMethods::WriteTextFile if files.try(&.["writeTextFile"]?).try(&.as_bool?)
      offered |= V1ResourceMethods::Terminal if capabilities.try(&.["terminal"]?).try(&.as_bool?)
      offered
    end

    private def v1_resource_requirement(method : String) : V1ResourceMethods?
      case method
      when Protocol::ClientMethod::FS_READ_TEXT_FILE
        V1ResourceMethods::ReadTextFile
      when Protocol::ClientMethod::FS_WRITE_TEXT_FILE
        V1ResourceMethods::WriteTextFile
      when Protocol::ClientMethod::TERMINAL_CREATE, Protocol::ClientMethod::TERMINAL_OUTPUT,
           Protocol::ClientMethod::TERMINAL_RELEASE, Protocol::ClientMethod::TERMINAL_WAIT_FOR_EXIT,
           Protocol::ClientMethod::TERMINAL_KILL
        V1ResourceMethods::Terminal
      end
    end

    # Handles a method call from the agent (e.g., session/request_permission).
    # If we have a registered handler, we invoke it and send the result back.
    # Otherwise, we respond with a method-not-found error.
    #
    # The handler runs in its own fiber: a handler that blocks (on the user,
    # on I/O) must not stall the dispatcher, or responses and notifications
    # behind it — such as the `cancelled` prompt response that follows a
    # `session/cancel` — are not read until it returns. Each response goes
    # back through the transport's serialized `send`. Notifications stay on
    # the dispatcher so `session/update` order is preserved.
    #
    # Dispatch order:
    #   1. Well-known methods with typed handlers (permission, fs/*, terminal/*)
    #   2. Generic `on_agent_request` callback
    #   3. Method-not-found error
    #
    # Returns true when a handler fiber was started (it records the outcome).
    private def handle_agent_request(msg : JSON::Any, wire_frame : Protocol::WireFrame?) : Bool
      # A nil `id` here is either `"id": null` — a valid, if discouraged,
      # request ID that we echo back — or a value we cannot represent
      # (fractional, out of range, bool, container). Echoing a coerced ID
      # would answer the wrong request, so the latter gets -32600 with
      # `"id": null`, as JSON-RPC 2.0 §5 requires.
      id = agent_request_id(msg)
      unless id || msg["id"]?.try(&.raw).nil?
        ClientLog.warn { "Rejecting agent request with an unusable JSON-RPC id" }
        reject_invalid_request("request id must be a string, an integer, or null")
        return false
      end

      method_name = msg["method"]?.try(&.as_s?)
      return false unless method_name

      params = msg["params"]?
      if id && @mcp_provider.active_outer?(id)
        @mcp_provider.reject_collision
        return false
      end

      params_json = wire_frame.try(&.params_json)
      if !v2_wire? && (required = v1_resource_requirement(method_name))
        if !@v1_resource_methods.includes?(required)
          rejection = Protocol::JsonRpcErrorObject.new(JsonRpcError::METHOD_NOT_FOUND,
            "Client did not advertise support for: #{method_name}", JSON::Any.new(method_name))
        else
          repeated = wire_frame.try { |frame| Protocol::WireFrame.repeated_members(frame.json, "jsonrpc", "method", "params") }
          if msg["jsonrpc"]?.try(&.as_s?) != "2.0" || repeated.try(&.includes?("jsonrpc")) || msg["result"]? || msg["error"]?
            rejection = Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_REQUEST, "Invalid JSON-RPC resource request")
          elsif repeated && !repeated.empty?
            rejection = Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Ambiguous resource request fields")
          end
          params_json ||= Protocol::WireFrame.field(wire_frame.json, "params") if wire_frame
        end
      elsif method_name == Protocol::ClientMethod::SESSION_REQUEST_PERMISSION
        permission_handler = @on_request_permission unless v2_wire?
        params_json ||= wire_frame.try { |frame| Protocol::WireFrame.field(frame.json, "params") }
        repeated_version = permission_handler && wire_frame.try { |frame| !Protocol::WireFrame.repeated_members(frame.json, "jsonrpc").empty? }
        if permission_handler && (msg["jsonrpc"]?.try(&.as_s?) != "2.0" || repeated_version || msg["result"]? || msg["error"]?)
          rejection = Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_REQUEST, "Invalid JSON-RPC permission request")
        elsif wire_frame && ambiguous_permission_request?(wire_frame, params_json)
          rejection = Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Ambiguous permission request fields")
        end
      elsif wire_frame && method_name == Protocol::ClientMethod::ELICITATION_CREATE
        if !Protocol::WireFrame.repeated_members(wire_frame.json, "method", "params").empty?
          rejection = Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Ambiguous elicitation request fields")
        end
        params_json ||= Protocol::WireFrame.field(wire_frame.json, "params")
      end

      ClientLog.debug { "Agent request: method=#{method_name} id=#{id}" }

      # Track the request before handing it off, so a `session_cancel` or
      # `$/cancel_request` read right after it can still answer it.
      # A null-id request isn't tracked: every such request would share the
      # one `nil` key, and all but one would go unanswered.
      entry = nil
      reply_id = id
      unless rejection
        session_id = params.try(&.as_h?).try(&.["sessionId"]?).try(&.as_s?)
        signal = Channel(Nil).new if v2_wire? && method_name == Protocol::ClientMethod::ELICITATION_CREATE
        entry = InFlightRequest.new(method_name, session_id, signal, typed_permission: !permission_handler.nil?)
      end
      if id && !track_agent_request(id, method_name, entry)
        rejection = Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_REQUEST, "Request ID is already outstanding")
        reply_id = nil
        entry = nil
      end

      if !v2_wire? && method_name == Protocol::ClientMethod::TERMINAL_CREATE && (sid = entry.try(&.session_id))
        registration = prepare_v1_terminal(sid)
        if registration.is_a?(Protocol::JsonRpcErrorObject)
          rejection = registration
        else
          terminal = registration
        end
      end
      prepared = if creation = terminal
                   -> { handle_v1_terminal_create(params, params_json, creation) }
                 elsif handler = permission_handler
                   -> { handle_typed_permission_request(handler, id, params, params_json).as(AgentReply) }
                 else
                   entry.try { |active_entry| prepare_agent_request(id, method_name, params, params_json, active_entry) }
                 end
      spawn(name: "acp-agent-request") do
        reply = rejection || (prepared ? prepared.call : route_agent_request(method_name, params, params_json))
        if (elicitation = entry) && id && elicitation.elicitation_parent_id
          send_request_elicitation_reply(id, elicitation, reply)
        elsif claim_agent_request(id, entry)
          sent : AgentReply?
          begin
            sent = send_agent_request_reply(reply_id, method_name, terminal, reply)
          ensure
            completion = settle_agent_input_reply(id, entry, sent)
          end
          enqueue_elicitation_completion(completion) if completion
        end
        @consecutive_dispatch_errors.set(0)
      rescue ex
        # Only the response write itself lands here (handler errors are
        # answered as JSON-RPC errors).
        # Once the connection is gone (closed, or the dispatcher stopped on
        # EOF) a failed write is expected, not a sign of a corrupt stream.
        if closed? || !@dispatcher_running
          ClientLog.debug { "Dropping answer to agent request id=#{id}: connection closed" }
        else
          record_dispatch_failure(ex)
        end
      ensure
        if pending_terminal = terminal
          @pending_mutex.synchronize { @v1_terminal_creates.delete(pending_terminal) }
        end
      end
      true
    end

    private def prepare_v1_terminal(session_id : String) : V1Terminal | Protocol::JsonRpcErrorObject
      @pending_mutex.synchronize do
        order = @subagent_registry.runtime_attachment_order(session_id)
        closed = @subagent_registry.closed_runtime?(session_id) || (!order && @v1_closed_terminal_sessions.includes?(session_id))
        if @disconnected || closed
          return Protocol::JsonRpcErrorObject.new(JsonRpcError::RESOURCE_NOT_FOUND, "Session is no longer active")
        end

        @v1_closed_terminal_sessions.delete(session_id) if order
        terminal = V1Terminal.new(session_id, order)
        @v1_terminal_creates.add(terminal)
        terminal
      end
    end

    private def send_agent_request_reply(id : Protocol::RequestId?, method : String, terminal : V1Terminal?, reply : AgentReply) : AgentReply
      case reply
      in Protocol::JsonRpcErrorObject
        respond_to_agent_error(id, reply.code, reply.message, reply.data)
        reply
      in JSON::Any, Protocol::RawJson
        if terminal
          send_v1_terminal_created(id, terminal, reply)
        elsif reply.is_a?(Protocol::RawJson)
          write_exact_agent_result(id, method, reply) do
            raise ConnectionClosedError.new if closed? || @v2_contract_unknown.get
          end
        else
          respond_to_agent(id, reply)
          reply
        end
      end
    end

    # A terminal becomes visible only when the transport starts its success reply.
    private def send_v1_terminal_created(id : Protocol::RequestId?, terminal : V1Terminal, reply : JSON::Any | Protocol::RawJson) : AgentReply
      terminal_id = if reply.is_a?(Protocol::RawJson)
                      reply.field("terminalId").try(&.as_s?) || raise ProtocolError.new("Missing terminalId in terminal creation result")
                    else
                      reply["terminalId"].as_s
                    end
      reserved = @pending_mutex.synchronize do
        raise ConnectionClosedError.new if @disconnected
        if invalidate_duplicate_terminal_id?(terminal_id)
          raise TerminalCreationRejected.new(JsonRpcError::INTERNAL_ERROR, DUPLICATE_TERMINAL_ID)
        end
        check_terminal_creation_session(terminal)
        @v1_terminals[terminal_id] = terminal
        true
      end

      check_connection = -> { raise ConnectionClosedError.new if closed? }
      make_visible = -> do
        @pending_mutex.synchronize do
          raise ConnectionClosedError.new if @disconnected
          check_terminal_creation_session(terminal)
          unless @v1_terminals[terminal_id]?.try(&.same?(terminal))
            raise TerminalCreationRejected.new(JsonRpcError::INTERNAL_ERROR, DUPLICATE_TERMINAL_ID)
          end

          terminal.visible = true
        end
        nil
      end
      sent = if reply.is_a?(Protocol::RawJson)
               write_exact_agent_result(id, Protocol::ClientMethod::TERMINAL_CREATE, reply, before_success_write: make_visible, &check_connection)
             else
               @transport.send_checked(Protocol.build_response_raw(id, reply), &make_visible)
               reply
             end
      sent
    rescue ex : TerminalCreationRejected
      error = Protocol::JsonRpcErrorObject.new(ex.code, ex.message || "Terminal creation rejected")
      respond_to_agent_error(id, error.code, error.message)
      error
    ensure
      if reserved && terminal_id && (!sent || sent.is_a?(Protocol::JsonRpcErrorObject))
        @pending_mutex.synchronize do
          @v1_terminals.delete(terminal_id) if @v1_terminals[terminal_id]?.try(&.same?(terminal))
        end
      end
    end

    private def check_terminal_creation_session(terminal : V1Terminal) : Nil
      if terminal.retired?
        raise TerminalCreationRejected.new(JsonRpcError::RESOURCE_NOT_FOUND, "Session is no longer active")
      end
    end

    # Protect active typed user input if its request ID is reused.
    private def track_agent_request(id : Protocol::RequestId, method : String, entry : InFlightRequest?) : Bool
      @pending_mutex.synchronize do
        existing = @in_flight[id]?
        if existing && (existing.reserve_id? || entry.try(&.reserve_id?) || method == Protocol::ClientMethod::ELICITATION_CREATE)
          next false
        end

        @in_flight[id] = entry if entry
        true
      end
    end

    # Check the exact offer before JSON::Any or typed decoding can collapse duplicates.
    private def ambiguous_permission_request?(frame : Protocol::WireFrame, params_json : String?) : Bool
      return true unless Protocol::WireFrame.repeated_members(frame.json, "method", "params").empty?
      return false unless params_json

      repeated = if v2_wire?
                   Protocol::WireFrame.repeated_members(params_json, "sessionId", "title", "subject", "options")
                 else
                   Protocol::WireFrame.repeated_members(params_json, "sessionId", "toolCall", "options")
                 end
      return true unless repeated.empty?
      raw = Protocol::RawJson.new(JSON::PullParser.new(params_json))
      return false unless options = raw.field("options").try(&.elements?)

      options.any? do |option|
        !Protocol::WireFrame.repeated_members(option.json, "optionId", "name", "kind").empty?
      end
    end

    # The answer to an agent request: a result, or a JSON-RPC error.
    private alias AgentReply = JSON::Any | Protocol::JsonRpcErrorObject | Protocol::RawJson

    # Allows version-specific request handling to observe wire-ordered state
    # on the dispatcher before running the user handler on its own fiber.
    private def prepare_agent_request(id : Protocol::RequestId?, method_name : String, params : JSON::Any?, params_json : String?, entry : InFlightRequest) : (-> AgentReply)?
      return unless method_name == Protocol::ClientMethod::ELICITATION_CREATE

      rejection = validate_elicitation_request(params, params_json, entry)
      -> { rejection || run_elicitation_handler(params, params_json, entry) }
    end

    # Runs the handler for an agent request and returns its answer; the
    # caller sends it unless the request was already answered by a cancel.
    private def route_agent_request(method_name : String, params : JSON::Any?, params_json : String?) : AgentReply
      case method_name
      when Protocol::ClientMethod::SESSION_REQUEST_PERMISSION
        handle_permission_request(params, params_json)
      when Protocol::ClientMethod::FS_READ_TEXT_FILE
        handle_v1_resource_method(params, @on_read_text_file, Protocol::ReadTextFileParams, method_name, params_json, "path", "line", "limit")
      when Protocol::ClientMethod::FS_WRITE_TEXT_FILE
        handle_v1_resource_method(params, @on_write_text_file, Protocol::WriteTextFileParams, method_name, params_json, "path", "content")
      when Protocol::ClientMethod::TERMINAL_CREATE
        handle_v1_terminal_create(params, params_json)
      when Protocol::ClientMethod::TERMINAL_OUTPUT
        handle_v1_resource_method(params, @on_terminal_output, Protocol::TerminalOutputParams, method_name, params_json, "terminalId")
      when Protocol::ClientMethod::TERMINAL_RELEASE
        handle_v1_resource_method(params, @on_release_terminal, Protocol::ReleaseTerminalParams, method_name, params_json, "terminalId")
      when Protocol::ClientMethod::TERMINAL_WAIT_FOR_EXIT
        handle_v1_resource_method(params, @on_wait_for_terminal_exit, Protocol::WaitForTerminalExitParams, method_name, params_json, "terminalId")
      when Protocol::ClientMethod::TERMINAL_KILL
        handle_v1_resource_method(params, @on_kill_terminal, Protocol::KillTerminalParams, method_name, params_json, "terminalId")
      else
        handle_unknown_agent_request(method_name, params, params_json)
      end
    end

    # Runs in receive order before the app handles the user interaction.
    private def validate_elicitation_request(params : JSON::Any?, params_json : String?, entry : InFlightRequest) : Protocol::JsonRpcErrorObject?
      fields = params.try(&.as_h?)
      mode = fields.try(&.["mode"]?).try(&.as_s?)
      unless @client_capabilities.elicitation.try(&.supports?(mode))
        code = v2_wire? && !@client_capabilities.elicitation ? JsonRpcError::METHOD_NOT_FOUND : JsonRpcError::INVALID_PARAMS
        return Protocol::JsonRpcErrorObject.new(code, "Elicitation mode not advertised by the client: #{mode.inspect}")
      end
      if params_json && !Protocol::WireFrame.repeated_members(params_json, "mode", "sessionId", "requestId", "toolCallId", "url", "elicitationId", "message", "requestedSchema").empty?
        return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Ambiguous elicitation request fields")
      end

      unless fields && fields["message"]?.try(&.as_s?)
        return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Elicitation requires a message")
      end

      session = fields["sessionId"]?
      request = fields["requestId"]?
      parent_id = nil
      if v2_wire?
        if session
          valid_scope = session.as_s? && !request
        else
          # This client issues integer IDs. A numeric string cannot name one.
          parent_id = request.try(&.as_i64?)
          valid_scope = parent_id && !fields.has_key?("toolCallId")
        end
        unless valid_scope
          return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "ACP v2 elicitation requires a sessionId or a requestId without toolCallId")
        end
      elsif !session.try(&.as_s?) && !(request && (request.raw.nil? || request.as_i64? || request.as_s?))
        return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "ACP v1 elicitation requires a sessionId or requestId")
      end

      if mode == "form"
        unless fields["requestedSchema"]?.try(&.as_h?)
          return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Missing form elicitation schema")
        end
      elsif mode == "url"
        url_id = fields["elicitationId"]?.try(&.as_s?)
        url = fields["url"]?.try(&.as_s?)
        unless url_id && url && Protocol.absolute_uri_syntax?(url)
          return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "URL elicitation requires an elicitationId and an absolute URL")
        end
      end
      return unless parent_id || url_id

      @pending_mutex.synchronize do
        if @disconnected || entry.answered?
          next Protocol::JsonRpcErrorObject.new(JsonRpcError::REQUEST_CANCELLED, "Request cancelled")
        end
        if parent_id && !@pending[parent_id.to_s]?.try(&.armed)
          next Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Elicitation requestId does not match a pending Client request")
        end
        if url_id
          if @url_elicitations.has_key?(url_id)
            next Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "URL elicitation ID is already outstanding")
          end
          entry.url_elicitation = @url_elicitations[url_id] = UrlElicitation.new(url_id)
        end

        entry.elicitation_parent_id = parent_id
        nil
      end
    end

    private def run_elicitation_handler(params : JSON::Any?, params_json : String?, entry : InFlightRequest) : AgentReply
      method = Protocol::ClientMethod::ELICITATION_CREATE
      return JSON.parse(Protocol::CreateElicitationResult.cancel.to_json) if entry.cancellation.try(&.closed?)

      form = params.try(&.as_h?).try(&.["mode"]?).try(&.as_s?) == "form"
      unless handler = @on_create_elicitation
        if form
          if v2_wire?
            return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Client cannot render an elicitation form")
          end
          return handle_v1_raw_form(params, params_json)
        end
        return handle_unknown_agent_request(method, params, (params_json unless raw_notification_representable?(params_json)))
      end
      callback = ->(input : Protocol::CreateElicitationParams) do
        input.cancellation = entry.cancellation
        if input.cancellation.try(&.closed?)
          Protocol::CreateElicitationResult.cancel
        else
          handler.call(input)
        end
      end
      handle_typed_elicitation(params_json || params.to_json, callback, form: form)
    end

    private def handle_typed_elicitation(json : String, handler : CreateElicitationHandler, *, form : Bool) : AgentReply
      v2 = v2_wire?
      input = begin
        if form
          Protocol::FormElicitation.from_json(json, v2: v2)
        else
          Protocol::ElicitationRequest.from_json(json)
        end
      rescue ex : JSON::Error
        return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Invalid elicitation: #{ex.message}")
      end
      schema = input.requested_schema_raw
      result = handler.call(input)
      if result.content_raw && !form
        raise ArgumentError.new("Exact elicitation content requires a form")
      end
      if schema
        result.content = nil if result.action.in?("decline", "cancel")
        if result.action == "accept"
          content = result.content_raw || result.content.try { |value| Protocol::RawJson.from_json(Protocol::WireFrame.encode(value)) }
          Protocol::FormElicitation.validate_submission(schema, content, v2: v2)
        end
      end
      encode_agent_result(result, exact: !result.content_raw.nil?)
    rescue ex
      ClientLog.error { "Error handling elicitation: #{ex.class}" }
      handler_error_reply(ex, "Invalid elicitation result: #{ex.message}")
    end

    private def encode_agent_result(result : JSON::Serializable, *, exact : Bool = false) : JSON::Any | Protocol::RawJson
      wire = Protocol::WireFrame.encode(result)
      unless exact
        projection = begin
          parse_agent_result(wire)
        rescue JSON::ParseException
          nil
        end
        return projection if projection && Protocol::WireFrame.encode(projection) == wire
      end
      Protocol::RawJson.from_json(wire)
    end

    private def parse_agent_result(wire : String) : JSON::Any
      parser = JSON::Parser.new(wire)
      parser.max_nesting -= 1 # Reserve the outer JSON-RPC object.
      parser.parse
    end

    private def handle_v1_raw_form(params : JSON::Any?, params_json : String?) : AgentReply
      method = Protocol::ClientMethod::ELICITATION_CREATE
      return handle_unknown_agent_request(method, params, nil) unless @on_agent_request
      return unrepresentable_request_params unless raw_notification_representable?(params_json)

      schema = begin
        request = Protocol::FormElicitation.from_json(params_json || params.to_json, v2: false)
        request.requested_schema_raw || raise JSON::ParseException.new("Missing form schema", 1, 1)
      rescue ex : JSON::Error
        return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Invalid form elicitation: #{ex.message}")
      end
      result = handle_unknown_agent_request(method, params, nil)
      return result unless result.is_a?(JSON::Any)

      fields = result.as_h?
      action = fields.try(&.["action"]?).try(&.as_s?)
      raise ArgumentError.new("Form reply requires a string action") unless fields && action

      if action == "accept"
        Protocol::FormElicitation.validate_submission(schema, fields["content"]?.try { |value| Protocol::RawJson.new(value) }, v2: false)
      elsif action.in?("decline", "cancel")
        reply_fields = fields.dup
        reply_fields.delete("content")
        return JSON::Any.new(reply_fields)
      end
      result
    rescue ex
      handler_error_reply(ex, "Invalid elicitation form result: #{ex.message}")
    end

    private class ElicitationReplyClaimed < Exception
    end

    # A parent ending and its pending elicitation's reply compete at the
    # writer boundary. A reply queued behind other traffic is still cancellable.
    private def send_request_elicitation_reply(id : Protocol::RequestId, entry : InFlightRequest, reply : AgentReply) : Nil
      claimed = false
      sent : AgentReply?
      preflight = -> do
        raise ConnectionClosedError.new if closed? || @v2_contract_unknown.get
        raise ElicitationReplyClaimed.new unless claim_agent_request(id, entry)

        claimed = true
        nil
      end
      sent = case reply
             in Protocol::JsonRpcErrorObject
               @transport.send_checked(Protocol.build_error_response(id, reply.code, reply.message, reply.data), &preflight)
               reply
             in JSON::Any
               @transport.send_checked(Protocol.build_response_raw(id, reply), &preflight)
               reply
             in Protocol::RawJson
               write_exact_agent_result(id, entry.method, reply, &preflight)
             end
    rescue ElicitationReplyClaimed
      # Another fiber owns the cancellation reply.
    rescue ex
      claimed ||= claim_agent_request(id, entry)
      raise ex
    ensure
      if claimed && (completion = settle_agent_input_reply(id, entry, sent))
        enqueue_elicitation_completion(completion)
      end
    end

    private def write_exact_agent_result(id : Protocol::RequestId?, method : String, result : Protocol::RawJson,
                                         *, before_success_write : (-> Nil)? = nil, &preflight : -> Nil) : Protocol::RawJson | Protocol::JsonRpcErrorObject
      started = false
      wire = JSON.build do |json|
        json.object do
          json.field("jsonrpc", "2.0")
          json.field("id", id)
          json.field("result", result)
        end
      end
      @transport.send_wire(Protocol::WireFrame.new(wire, require_exact: true)) do
        preflight.call
        before_success_write.try(&.call)
        started = true
      end
      result
    rescue ex : ProtocolError | JSON::Error | FrameTooLargeError
      raise ex if started

      message = if method == Protocol::ClientMethod::ELICITATION_CREATE
                  "Cannot send exact elicitation content"
                else
                  "Cannot send exact result for #{method}"
                end
      error = Protocol::JsonRpcErrorObject.new(JsonRpcError::INTERNAL_ERROR, message)
      @transport.send_checked(Protocol.build_error_response(id, error.code, error.message), &preflight)
      error
    end

    # Releases a reserved request ID after its reply. An elicitation can
    # receive a completion while the callback is still returning its decision.
    private def settle_agent_input_reply(id : Protocol::RequestId?, entry : InFlightRequest?, reply : AgentReply?) : ElicitationCompletion?
      return unless entry && entry.reserve_id?

      @pending_mutex.synchronize do
        @in_flight.delete(id) if id && @in_flight[id]?.try(&.same?(entry))
        next unless entry.method == Protocol::ClientMethod::ELICITATION_CREATE

        entry.cancellation.try(&.close) unless reply
        elicitation = entry.url_elicitation
        next unless elicitation && @url_elicitations[elicitation.id]?.try(&.same?(elicitation))

        action = case reply
                 when JSON::Any         then reply.as_h?.try(&.["action"]?).try(&.as_s?)
                 when Protocol::RawJson then reply.field("action").try(&.as_s?)
                 end
        accepted = action == "accept"
        completion = elicitation.completion if accepted
        if accepted && !completion
          elicitation.accepted = true
        else
          abandon_url_elicitation(entry)
        end
        completion
      end
    end

    private def enqueue_elicitation_completion(completion : ElicitationCompletion) : Nil
      @dispatch_events.send(completion)
    rescue Channel::ClosedError
      # The connection closed before the deferred callback could run.
    end

    # Removes the reservation and buffered notification. The caller holds @pending_mutex.
    private def abandon_url_elicitation(entry : InFlightRequest) : Nil
      if elicitation = entry.url_elicitation
        if @url_elicitations[elicitation.id]?.try(&.same?(elicitation))
          @url_elicitations.delete(elicitation.id)
        end
        elicitation.completion = nil
        entry.url_elicitation = nil
      end
    end

    # Delegates an unrecognized agent request to the generic handler, or
    # responds with -32601 Method not found if no handler is set.
    #
    # Extension methods (`_`-prefixed) reach `on_agent_request` under their
    # full wire name. Without a handler they get -32601 like any other
    # unknown method (extensibility#custom-requests: "If the receiving end
    # doesn't recognize the custom method name, it should respond with the
    # standard 'Method not found' error"), with the method name as `data`.
    private def handle_unknown_agent_request(method_name : String, params : JSON::Any?, params_json : String?) : AgentReply
      if handler = @on_agent_request
        return unrepresentable_request_params if params_json
        begin
          handler.call(method_name, params || JSON::Any.new(nil))
        rescue ex
          ClientLog.error { "Error in agent request handler for #{method_name}: #{ex.message}" }
          handler_error_reply(ex, ex.message || "Handler error")
        end
      else
        Protocol::JsonRpcErrorObject.new(
          JsonRpcError::METHOD_NOT_FOUND,
          "Client does not handle method: #{method_name}",
          JSON::Any.new(method_name)
        )
      end
    end

    private def handle_v1_terminal_create(params : JSON::Any?, params_json : String?, creation : V1Terminal? = nil) : AgentReply
      handle_v1_resource_method(params, @on_create_terminal, Protocol::CreateTerminalParams, Protocol::ClientMethod::TERMINAL_CREATE, params_json,
        "command", "args", "env", "cwd", "outputByteLimit", terminal_creation: creation)
    end

    # Decode known resource requests before handing them to either callback.
    private def handle_v1_resource_method(
      params : JSON::Any?,
      handler,
      params_type,
      method_name : String,
      params_json : String?,
      *fields : String,
      terminal_creation : V1Terminal? = nil,
    ) : AgentReply
      return handle_unknown_agent_request(method_name, params, nil) unless handler || @on_agent_request

      typed_params = begin
        source = JSON::PullParser.new(params_json || params.to_json)
        input = params_type.new(Protocol::WireFrame.read_with_unique_members(source, "sessionId", *fields))
        case input
        when Protocol::ReadTextFileParams, Protocol::WriteTextFileParams
          raise ArgumentError.new("File path must be absolute") unless Protocol.absolute_path?(input.path)
          if input.is_a?(Protocol::ReadTextFileParams) && input.line == 0
            raise ArgumentError.new("File line numbers start at 1")
          end
        when Protocol::CreateTerminalParams
          if (cwd = input.cwd) && !Protocol.absolute_path?(cwd)
            raise ArgumentError.new("Terminal working directory must be absolute")
          end
          if input.command.includes?('\0') || input.args.try(&.any?(&.includes?('\0')))
            raise ArgumentError.new("Terminal commands and arguments cannot contain NUL")
          end
        end
        input
      rescue ex
        ClientLog.error { "Failed to parse #{method_name} params: #{ex.message}" }
        return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Invalid params for #{method_name}: #{ex.message}")
      end
      if terminal_creation && typed_params.is_a?(Protocol::CreateTerminalParams)
        terminal_creation.output_byte_limit = typed_params.output_byte_limit
      end
      terminal_id = typed_params.terminal_id if !v2_wire? && typed_params.responds_to?(:terminal_id)
      if terminal_id
        releasing = typed_params.is_a?(Protocol::ReleaseTerminalParams)
        terminal = v1_terminal_for_request(terminal_id, typed_params.session_id, releasing)
        unless terminal
          data = JSON::Any.new({"terminalId" => JSON::Any.new(terminal_id)})
          return Protocol::JsonRpcErrorObject.new(JsonRpcError::RESOURCE_NOT_FOUND, "Terminal not found", data)
        end
      end

      reply = if h = handler
                # Exceptions in the callback are handler failures, not invalid params.
                begin
                  result = h.call(typed_params)
                  released = releasing
                  if terminal && result.is_a?(Protocol::TerminalOutputResult)
                    encode_v1_terminal_output(result, terminal)
                  else
                    collision = terminal_id_collision(result.terminal_id) if result.is_a?(Protocol::CreateTerminalResult)
                    collision || encode_agent_result(result)
                  end
                rescue ex
                  ClientLog.error { "Error in #{method_name} handler: #{ex.message}" }
                  handler_error_reply(ex, ex.message || "Handler error")
                end
              else
                raw = handle_unknown_agent_request(method_name, params, (params_json unless raw_notification_representable?(params_json)))
                result_fields = raw.as_h? if raw.is_a?(JSON::Any)
                released = releasing && !!result_fields
                if terminal && method_name == Protocol::ClientMethod::TERMINAL_OUTPUT && raw.is_a?(JSON::Any)
                  encode_v1_terminal_output(raw, terminal)
                else
                  if method_name == Protocol::ClientMethod::TERMINAL_CREATE
                    collision = terminal_id_collision(result_fields.try(&.["terminalId"]?).try(&.as_s?))
                  end
                  collision || validate_v1_resource_reply(method_name, raw)
                end
              end
      reply
    ensure
      if releasing && terminal_id && terminal
        @pending_mutex.synchronize do
          if released || (reply && (!reply.is_a?(Protocol::JsonRpcErrorObject) || reply.code == JsonRpcError::RESOURCE_NOT_FOUND))
            @v1_terminals[terminal_id] = nil if @v1_terminals[terminal_id]?.try(&.same?(terminal))
          else
            terminal.releasing = false
          end
        end
      end
    end

    # A callback may already have replaced the handle, even if its reply
    # cannot be serialized. The caller holds @pending_mutex.
    private def invalidate_duplicate_terminal_id?(terminal_id : String) : Bool
      return false unless @v1_terminals.has_key?(terminal_id)

      @v1_terminals[terminal_id] = nil
      true
    end

    private def terminal_id_collision(terminal_id : String?) : Protocol::JsonRpcErrorObject?
      return if v2_wire? || !terminal_id

      if @pending_mutex.synchronize { invalidate_duplicate_terminal_id?(terminal_id) }
        Protocol::JsonRpcErrorObject.new(JsonRpcError::INTERNAL_ERROR, DUPLICATE_TERMINAL_ID)
      end
    end

    # Claim a release before invoking the callback, which may yield.
    private def v1_terminal_for_request(terminal_id : String, session_id : String, release : Bool) : V1Terminal?
      @pending_mutex.synchronize do
        terminal = @v1_terminals[terminal_id]?
        next unless terminal && terminal.visible? && !terminal.releasing? && terminal.session_id == session_id

        terminal.releasing = true if release
        terminal
      end
    end

    # Use the newest complete characters that fit after normalizing invalid UTF-8.
    private def normalize_terminal_output(output : String, limit : UInt64?) : {String, Bool}
      text = output.valid_encoding? ? output : output.scrub
      return {text, false} unless limit && text.bytesize.to_u64 > limit

      start = text.bytesize - limit.to_i
      while start < text.bytesize && (text.byte_at(start) & 0xc0_u8) == 0x80_u8
        start += 1
      end
      {text.byte_slice(start), true}
    end

    private def encode_v1_terminal_output(result : Protocol::TerminalOutputResult, terminal : V1Terminal) : AgentReply
      text, trimmed = normalize_terminal_output(result.output, terminal.output_byte_limit)
      result.output = text
      previously_truncated = terminal.output_truncated?
      result.truncated = true if trimmed || previously_truncated

      reply = encode_agent_result(result)
      if result.truncated? && !previously_truncated
        if reply.is_a?(Protocol::RawJson)
          # Leave room for the JSON-RPC envelope without projecting exact values.
          parser = JSON::PullParser.new(reply.json)
          parser.max_nesting -= 1
          parser.skip
        end
        terminal.mark_output_truncated
      end
      reply
    end

    private def encode_v1_terminal_output(result : JSON::Any, terminal : V1Terminal) : AgentReply
      fields = result.as_h?
      if fields && (output = fields["output"]?.try(&.as_s?)) && !(truncated = fields["truncated"]?.try(&.as_bool?)).nil?
        text, trimmed = normalize_terminal_output(output, terminal.output_byte_limit)
        fields = fields.dup
        fields["output"] = JSON::Any.new(text)
        fields["truncated"] = JSON::Any.new(truncated || trimmed || terminal.output_truncated?)
        result = JSON::Any.new(fields)
      end

      reply = validate_v1_resource_reply(Protocol::ClientMethod::TERMINAL_OUTPUT, result)
      terminal.mark_output_truncated if reply.is_a?(JSON::Any) && reply["truncated"].as_bool
      reply
    end

    private def validate_v1_resource_reply(method : String, reply : AgentReply) : AgentReply
      return reply unless reply.is_a?(JSON::Any)

      # Validate a wire-ready copy so a caller's mutable view cannot change the reply.
      result = parse_agent_result(Protocol::WireFrame.encode(reply))
      fields = result.as_h?
      problem = fields ? v1_resource_reply_problem(method, fields) : "The result must be an object"
      return result unless problem

      Protocol::JsonRpcErrorObject.new(JsonRpcError::INTERNAL_ERROR, "Invalid result for #{method}. #{problem}")
    rescue JSON::Error
      Protocol::JsonRpcErrorObject.new(JsonRpcError::INTERNAL_ERROR, "Cannot serialize result for #{method}")
    end

    private def v1_resource_reply_problem(method : String, fields : Hash(String, JSON::Any)) : String?
      return "Metadata must be an object or null" unless valid_resource_metadata?(fields)

      case method
      when Protocol::ClientMethod::FS_READ_TEXT_FILE
        "File read results require string content" unless fields["content"]?.try(&.as_s?)
      when Protocol::ClientMethod::TERMINAL_CREATE
        "Terminal creation results require a string terminalId" unless fields["terminalId"]?.try(&.as_s?)
      when Protocol::ClientMethod::TERMINAL_OUTPUT
        unless fields["output"]?.try(&.as_s?) && !fields["truncated"]?.try(&.as_bool?).nil?
          return "Terminal output results require string output and boolean truncated"
        end
        if (status = fields["exitStatus"]?) && !status.raw.nil?
          status_fields = status.as_h?
          return "Terminal exitStatus must be an object or null" unless status_fields
          return "Terminal exitStatus metadata must be an object or null" unless valid_resource_metadata?(status_fields)

          v1_exit_status_problem(status_fields)
        end
      when Protocol::ClientMethod::TERMINAL_WAIT_FOR_EXIT
        v1_exit_status_problem(fields)
      end
    end

    private def valid_resource_metadata?(fields : Hash(String, JSON::Any)) : Bool
      metadata = fields["_meta"]?
      metadata.nil? || metadata.raw.nil? || !metadata.as_h?.nil?
    end

    private def v1_exit_status_problem(fields : Hash(String, JSON::Any)) : String?
      if (code = fields["exitCode"]?) && !code.raw.nil?
        number = code.as_i64?
        return "Terminal exitCode must be an unsigned 32-bit integer or null" unless number && 0 <= number <= UInt32::MAX
      end
      if (signal = fields["signal"]?) && !signal.raw.nil? && !signal.as_s?
        "Terminal signal must be a string or null"
      end
    end

    private def handle_typed_permission_request(handler : RequestPermissionHandler, id : Protocol::RequestId?, params : JSON::Any?, params_json : String?) : AgentReply
      input = begin
        wire = params_json || Protocol::WireFrame.encode(params)
        request = Protocol::RequestPermissionParams.from_json(wire)
        tool = Protocol::WireFrame.field(wire, "toolCall")
        unless request.tool_call.tool_call_id && tool && Protocol::WireFrame.repeated_members(tool, "toolCallId").empty?
          return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Permission request requires an unambiguous tool call ID")
        end
        request
      rescue JSON::ParseException
        return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Malformed ACP v1 permission request")
      end
      offered_ids = input.options.map(&.option_id)
      if offered_ids.uniq.size != offered_ids.size
        return Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Permission request options must have unique IDs")
      end
      input.request_id = id
      validate_permission_reply(encode_agent_result(handler.call(input)), offered_ids)
    rescue ex
      ClientLog.error { "Error handling permission request: #{ex.message}" }
      handler_error_reply(ex, "Permission handler error: #{ex.message}")
    end

    # Handles a `session/request_permission` request from the agent.
    # Delegates to the on_agent_request handler or auto-denies.
    private def handle_permission_request(params : JSON::Any?, params_json : String?) : AgentReply
      if handler = @on_agent_request
        return unrepresentable_request_params unless raw_notification_representable?(params_json)
        options = params.try(&.as_h?).try(&.["options"]?).try(&.as_a?)
        offered_ids = options.try(&.compact_map { |option| option.as_h?.try(&.["optionId"]?).try(&.as_s?) }) || [] of String
        begin
          reply = handler.call(Protocol::ClientMethod::SESSION_REQUEST_PERMISSION, params || JSON::Any.new(nil))
          validate_permission_reply(normalize_v1_permission_reply(reply), offered_ids)
        rescue ex
          ClientLog.error { "Error handling permission request: #{ex.message}" }
          handler_error_reply(ex, "Permission handler error: #{ex.message}")
        end
      else
        # No handler — auto-cancel the permission request.
        #
        # The ACP spec models `RequestPermissionResponse.outcome` as a nested
        # `RequestPermissionOutcome` object, so the result MUST be
        # `{"outcome": {"outcome": "cancelled"}}`, not a bare
        # `{"outcome": "cancelled"}`. Agents (e.g. Gemini) silently reject the
        # un-nested form and keep re-requesting permission, which spins the
        # prompt turn until it times out. Reuse the typed builder so this path
        # stays consistent with `Protocol::RequestPermissionResult.cancelled`.
        ClientLog.warn { "No handler for permission request; auto-cancelling" }
        cancelled_permission
      end
    end

    # Adapt the legacy raw callback shapes to the v1 wire result.
    private def normalize_v1_permission_reply(reply : JSON::Any) : JSON::Any
      return reply unless (fields = reply.as_h?) && (outcome = fields["outcome"]?)

      if outcome.as_s? == "cancelled"
        return JSON::Any.new(fields.merge({"outcome" => cancelled_permission["outcome"]}))
      end
      if (decision = outcome.as_h?) && !decision.has_key?("outcome") && (id = decision["selected"]?.try(&.as_s?))
        if (canonical_id = decision["optionId"]?) && canonical_id.as_s? != id
          return reply
        end

        selected = decision.dup
        selected.delete("selected")
        selected["outcome"] = JSON::Any.new("selected")
        selected["optionId"] = JSON::Any.new(id)
        return JSON::Any.new(fields.merge({"outcome" => JSON::Any.new(selected)}))
      end
      reply
    end

    # Match selected IDs against the options as received, before calling app code.
    private def validate_permission_reply(reply : JSON::Any | Protocol::RawJson, offered_ids : Array(String), *, allow_future : Bool = false) : AgentReply
      if reply.is_a?(Protocol::RawJson)
        outcome = reply.field("outcome", unique: true)
        kind = outcome.try(&.field("outcome", unique: true)).try(&.as_s?)
        id = outcome.try(&.field("optionId", unique: true)).try(&.as_s?) if kind == "selected"
      else
        outcome = reply.as_h?.try(&.[]?("outcome")).try(&.as_h?)
        kind = outcome.try(&.[]?("outcome")).try(&.as_s?)
        id = outcome.try(&.[]?("optionId")).try(&.as_s?) if kind == "selected"
      end

      case kind
      when "selected"
        return reply if id && offered_ids.count(id) == 1
      when "cancelled"
        return reply
      else
        return reply if allow_future && kind
      end

      Protocol::JsonRpcErrorObject.new(JsonRpcError::INTERNAL_ERROR, "Permission handler returned an invalid outcome or option ID")
    end

    private def unrepresentable_request_params : Protocol::JsonRpcErrorObject
      Protocol::JsonRpcErrorObject.new(JsonRpcError::INVALID_PARAMS, "Request parameters cannot be represented as JSON::Any")
    end

    # The `cancelled` outcome for a `session/request_permission` request.
    private def cancelled_permission : JSON::Any
      JSON.parse(Protocol::RequestPermissionResult.cancelled.to_json)
    end

    # Marks pending user input answered. The caller holds @pending_mutex.
    private def claim_session_inputs(session_ids : Array(String), *, elicitations : Bool) : Hash(Protocol::RequestId, InFlightRequest)
      pending = @in_flight.select do |_id, req|
        method = req.method
        session = req.session_id
        !req.answered? && session && session_ids.includes?(session) &&
          (method == Protocol::ClientMethod::SESSION_REQUEST_PERMISSION ||
            (elicitations && method == Protocol::ClientMethod::ELICITATION_CREATE))
      end
      pending.each { |id, req| claim_cancelled_input(id, req) }
      pending
    end

    # Claims only elicitations attached to the retiring outbound request.
    # The caller holds @pending_mutex.
    private def claim_request_elicitations(parent_id : Int64) : Hash(Protocol::RequestId, InFlightRequest)
      pending = @in_flight.select { |_id, entry| entry.elicitation_parent_id == parent_id && !entry.answered? }
      pending.each { |id, entry| claim_cancelled_input(id, entry) }
      pending
    end

    # A blocked cancel write must not delay other responses on the dispatcher.
    private def queue_cancelled_session_inputs(pending : Hash(Protocol::RequestId, InFlightRequest)?) : Nil
      return unless pending && !pending.empty?

      spawn(name: "acp-session-input-cancel") { answer_cancelled_session_inputs(pending) }
    end

    # Clears URL completion state and retains reserved IDs through the cancel
    # reply. The caller holds @pending_mutex.
    private def claim_cancelled_input(id : Protocol::RequestId, req : InFlightRequest) : Nil
      req.answered = true
      req.cancellation.try(&.close)
      abandon_url_elicitation(req)
      @in_flight.delete(id) unless req.reserve_id?
    end

    # Resolves claimed user input independently from the callback fibers.
    private def answer_cancelled_session_inputs(pending : Hash(Protocol::RequestId, InFlightRequest)) : Nil
      pending.each do |id, req|
        result = if req.method == Protocol::ClientMethod::SESSION_REQUEST_PERMISSION
                   cancelled_permission
                 else
                   JSON.parse(Protocol::CreateElicitationResult.cancel.to_json)
                 end
        respond_to_agent(id, result)
      rescue ex : TransportError | IO::Error
        ClientLog.debug { "Could not answer cancelled input id=#{id}: #{ex.message}" }
      ensure
        settle_agent_input_reply(id, req, nil)
      end
    end

    # The answer to an agent request whose handler raised. A handler that
    # raises `JsonRpcError` chooses the error the agent sees — e.g. -32002
    # for a missing file (error#unknown-sessions) or -32800 for a cancelled
    # request (cancellation) — so its code, message and data are sent as-is.
    # Any other exception becomes -32603 with `fallback` as the message.
    private def handler_error_reply(ex : Exception, fallback : String) : Protocol::JsonRpcErrorObject
      # An error the agent returned to a request the handler made itself
      # describes that other request, not this one: don't echo it back.
      if ex.is_a?(JsonRpcError) && !ex.received?
        Protocol::JsonRpcErrorObject.new(ex.code, ex.message || fallback, ex.data)
      else
        Protocol::JsonRpcErrorObject.new(JsonRpcError::INTERNAL_ERROR, fallback)
      end
    end

    # Claims an agent request's answer unless cancellation already won.
    # Typed user input retains the ID until the reply write ends.
    # Untracked (null-id) requests are always answered.
    private def claim_agent_request(id : Protocol::RequestId?, entry : InFlightRequest?) : Bool
      return true unless id && entry
      @pending_mutex.synchronize do
        # Ask the entry, not the map: when the agent reused the ID of a request
        # still in flight, the map holds only the newer one, and whichever of
        # the two finishes first must not make the other look cancelled.
        return false if entry.answered?
        if entry.reserve_id?
          entry.answered = true
        elsif @in_flight[id]?.try(&.same?(entry))
          @in_flight.delete(id)
        end
        true
      end
    end

    # Handles an incoming `$/cancel_request`. A tracked request whose method
    # is in `CANCEL_ANSWERED_EARLY` is answered now — `cancelled` for a
    # permission request, -32800 otherwise — and its handler's late answer is
    # dropped. Other requests are left to their handler, which still answers
    # them. The notification is then passed to `on_notification`, so the
    # application can stop the work.
    private def handle_cancel_request(params : JSON::Any?, params_json : String?) : Nil
      cancellation = begin
        json = params_json || params.try { |value| Protocol::WireFrame.encode(value) }
        Protocol::CancelRequestParams.from_json(json) if json
      rescue JSON::Error
        nil
      end
      return unless cancellation

      id = cancellation.request_id
      entry = nil
      active = false
      if id
        active = @mcp_provider.cancel(id)
        unless active
          active = @pending_mutex.synchronize do
            req = @in_flight[id]?
            next false unless req && !req.answered?

            if CANCEL_ANSWERED_EARLY.includes?(req.method)
              claim_cancelled_input(id, req)
              entry = req
            end
            true
          end
        end
      end
      return if v2_wire? && !active

      if id && entry
        ClientLog.info { "Agent cancelled request id=#{id} (#{entry.method})" }
        begin
          if entry.method == Protocol::ClientMethod::SESSION_REQUEST_PERMISSION
            respond_to_agent(id, cancelled_permission)
          elsif v2_wire? && entry.method == Protocol::ClientMethod::ELICITATION_CREATE
            respond_to_agent(id, JSON.parse(Protocol::CreateElicitationResult.cancel.to_json))
          else
            respond_to_agent_error(id, JsonRpcError::REQUEST_CANCELLED, "Request cancelled")
          end
        rescue ex : TransportError
          ClientLog.debug { "Could not answer cancelled request id=#{id}: #{ex.message}" }
        ensure
          settle_agent_input_reply(id, entry, nil)
        end
      end

      if @on_notification && params_json && !raw_notification_representable?(params_json)
        wire = Protocol::RawJson.from_json(params_json)
        params = Protocol::PreservedJson.new(wire, project_object_members: true, project_nested_objects: true).value
      end
      deliver_raw_notification(Protocol::ProtocolMethod::CANCEL_REQUEST, params)
    end

    # Tracks v2 child associations and per-entity cancel markers before the
    # next application callback sees the update.
    protected def observe_v2_session_update(session_id : String, update : Hash(String, JSON::Any), update_json : String? = nil) : Bool
      @pending_mutex.synchronize do
        return false if @disconnected

        registry = @subagent_registry
        waiting_to_write = registry.setup_waiting_to_write?(session_id) && !registry.resume_timed_out?(session_id)
        replaying = !waiting_to_write && !!@cursor_registry.try(&.replaying?(session_id))
        applied = registry.observe_v2_update(session_id, update, update_json, replaying: replaying)
        return true if applied.nil? # Deliver the raw update without follow-up effects.
        return false unless applied

        case update["sessionUpdate"]?.try(&.as_s?)
        when "subagent_update"
          if child_id = update["sessionId"]?.try(&.as_s?)
            @cursor_registry.try(&.include_child(session_id, child_id))
          end
        when "replay_complete"
          unless waiting_to_write
            @cursor_registry.try(&.replay_complete(session_id))
            @session_choices.replay_complete(session_id)
          end
        when "prompt_suggestions_update"
          return false unless @suggestion_content_types &&
                              !@cursor_registry.try(&.replaying?(session_id)) &&
                              !registry.child?(session_id) &&
                              registry.current_updates?(session_id)
        when "state_update"
          unless replaying
            registry.observe_root_state(session_id, update_json || Protocol::WireFrame.encode(update))
          end
        when "config_option_update"
          @session_choices.observe_options(session_id, update_json || Protocol::WireFrame.encode(update))
        when "available_commands_update"
          if registry.current_updates?(session_id) && !@cursor_registry.try(&.replaying?(session_id))
            @session_choices.observe_commands(session_id, update_json || Protocol::WireFrame.encode(update))
          end
        end
        true
      end
    end

    # Records cursor state before notifying an application handler.
    protected def observe_cursor_update(session_id : String, update : Protocol::CursorUpdate) : Nil
      @pending_mutex.synchronize do
        return if @disconnected

        return if v2_wire? && !@subagent_registry.accepts_cursor_updates?(session_id)

        @cursor_registry.try(&.observe(session_id, update))
      end
    end

    # Runs under the pending-request mutex.
    private def reserve_cursor_replay(request_id : String, method : String, params : Hash(String, JSON::Any)?) : Nil
      return unless (registry = @cursor_registry) && params && (session_id = params["sessionId"]?.try(&.as_s?))

      if v2_wire?
        return unless method == Protocol::AgentMethod::SESSION_RESUME
        return unless replay_type = params["replayFrom"]?.try(&.as_h?).try(&.["type"]?).try(&.as_s?)

        registry.reserve_replay(request_id, session_id, full: replay_type == "start")
      else
        return unless method == Protocol::AgentMethod::SESSION_LOAD

        registry.reserve_replay(request_id, session_id, full: true)
      end
    end

    # Handles an incoming notification from the agent.
    private def handle_notification(msg : JSON::Any, frame : Protocol::WireFrame? = nil) : Nil
      method_name = msg["method"]?.try(&.as_s?)
      return unless method_name

      params = msg["params"]?
      params_json = frame.try(&.params_json)
      exact_params = method_name.in?(Protocol::AgentMethod::SESSION_UPDATE, Protocol::ProtocolMethod::CANCEL_REQUEST,
        Protocol::ClientMethod::ELICITATION_COMPLETE, Protocol::ClientMethod::AUTH_STATUS_UPDATE)
      if frame && !params_json && exact_params
        params_json = Protocol::WireFrame.field(frame.json, "params")
      end
      if params_json && !exact_params
        ClientLog.warn { "Ignoring notification with parameters outside the range of JSON::Any" }
        return
      end

      ClientLog.debug { "Notification: method=#{method_name}" }

      case method_name
      when Protocol::AgentMethod::SESSION_UPDATE
        handle_session_update(params, params_json)
      when Protocol::ProtocolMethod::CANCEL_REQUEST
        return unless msg["jsonrpc"]?.try(&.as_s?) == "2.0"
        return if msg["result"]? || msg["error"]?
        return if frame && !Protocol::WireFrame.repeated_members(frame.json, "jsonrpc", "method", "params").empty?

        handle_cancel_request(params, params_json)
      when Protocol::ClientMethod::ELICITATION_COMPLETE
        return unless msg["jsonrpc"]?.try(&.as_s?) == "2.0"
        return if msg["result"]? || msg["error"]?
        return if frame && !Protocol::WireFrame.repeated_members(frame.json, "jsonrpc", "method", "params").empty?

        handle_elicitation_complete(params, params_json)
      when Protocol::ClientMethod::AUTH_STATUS_UPDATE
        handle_auth_status_update(params, params_json)
      else
        # Delegate to the generic notification handler.
        # Extension notifications (prefixed with `_`) are also routed here.
        if @on_notification
          deliver_raw_notification(method_name, params)
        else
          if Protocol::ExtensionMethod.extension?(method_name)
            ClientLog.debug { "Unhandled extension notification: #{method_name}" }
          else
            ClientLog.debug { "Unhandled notification: #{method_name}" }
          end
        end
      end
    end

    private def deliver_raw_session_update(params : JSON::Any?, params_json : String?) : Nil
      return unless @on_notification && raw_notification_representable?(params_json)

      deliver_raw_notification(Protocol::AgentMethod::SESSION_UPDATE, params)
    end

    # Whether the original notification parameters fit in JSON::Any.
    private def raw_notification_representable?(params_json : String?) : Bool
      JSON.parse(params_json) if params_json
      true
    rescue JSON::ParseException
      false
    end

    # Handles a `session/update` notification by parsing it and
    # invoking the registered update handler.
    private def handle_session_update(params : JSON::Any?, params_json : String?) : Nil
      return unless params

      # Params that aren't a usable object can't be typed, but they are still
      # a notification the agent sent us: hand them to `on_notification`
      # rather than dropping them on the floor.
      raw_h = params.as_h?
      unless raw_h
        ClientLog.warn { "session/update params are not an object" }
        deliver_raw_session_update(params, params_json)
        return
      end

      # Compatibility: Ensure 'sessionUpdate' is present for discriminator.
      # The ACP spec uses "sessionUpdate" as the discriminator field.
      # Some legacy agents may send "type" instead, so we normalize
      # "type" → "sessionUpdate" for backward compatibility.
      raw_params = raw_h.dup
      plan_operation = false
      child_state_update = false
      cursor_update = false
      if update = raw_params["update"]?
        update_h = update.as_h?
        unless update_h
          ClientLog.warn { "session/update `update` payload is not an object" }
          deliver_raw_session_update(params, params_json)
          return
        end
        update_h = update_h.dup
        if !update_h.has_key?("sessionUpdate") && update_h.has_key?("type")
          update_h["sessionUpdate"] = update_h["type"]
          raw_params["update"] = JSON::Any.new(update_h)
          params_json = replace_session_update_field(params_json, "sessionUpdate", update_h["type"]) if params_json
        end
        kind = update_h["sessionUpdate"]?.try(&.as_s?)
        plan_operation = kind == "plan_update" || kind == "plan_removed"
        child_state_update = kind == "subagent_update" || kind == "config_option_update" || kind == "config_options_update"
        cursor_update = kind == "cursor_update"
      end

      if update_h && (sid = raw_params["sessionId"]?.try(&.as_s?))
        case kind
        when "current_mode_update"
          if mode = update_h["currentModeId"]?.try(&.as_s?)
            @pending_mutex.synchronize { @session_choices.observe_mode(sid, mode) unless @disconnected }
          end
        when "config_option_update", "config_options_update"
          wire = params_json ? Protocol::WireFrame.field(params_json, "update") : Protocol::WireFrame.encode(update_h)
          if wire
            @pending_mutex.synchronize { @session_choices.observe_options(sid, wire) unless @disconnected }
          end
        end
      end

      return if cursor_update && !@cursor_registry
      if kind == "prompt_suggestions_update"
        return unless (suggestion_types = @suggestion_content_types) && prompt_suggestions_live?(raw_params)
      end

      handler = @on_update
      unless handler || cursor_update || suggestion_types || (plan_operation && @client_capabilities.plan) || (child_state_update && @subagents_enabled)
        # No typed handler registered. `session/update` is still a
        # notification, so hand it to the generic notification handler rather
        # than dropping it — a client that only registers `on_notification`
        # would otherwise never see any session updates at all.
        deliver_raw_session_update(params, params_json)
        return
      end

      # Parse and invoke in separate steps. Folding them into one `begin`
      # would let a `JSON::SerializableError` raised by the *handler* (user
      # code deserializing something of its own) be mistaken for a failure to
      # parse the update, re-delivering the same notification to
      # `on_notification` a second time.
      update_params = begin
        json = params_json || ((cursor_update || suggestion_types) ? Protocol::WireFrame.encode(raw_params) : raw_params.to_json)
        Protocol::SessionUpdateParams.from_json(json)
      rescue ex : JSON::ParseException
        ClientLog.warn { "Failed to parse session/update: #{ex.message}" }
        # Try the raw notification handler as fallback.
        deliver_raw_session_update(params, params_json) unless suggestion_types
        return
      end

      @pending_mutex.synchronize do
        update_params.before_load_response = @session_choices.loading?(update_params.session_id)
      end
      if plan_operation && @client_capabilities.plan
        return unless track_plan_operation(update_params.session_id, update_params.update)
      end
      if @subagents_enabled
        update_params = observe_subagent_update(@subagent_registry, update_params) || return
      end
      if cursor = update_params.update.as?(Protocol::CursorUpdate)
        observe_cursor_update(update_params.session_id, cursor)
      end
      if suggestion_types && (suggestions = update_params.update.as?(Protocol::PromptSuggestionsUpdate))
        suggestions.suggestions.select!(&.allowed?(suggestion_types))
        unless handler
          list = Protocol::PromptSuggestionList(Protocol::PromptSuggestion).notification_projection(suggestions.suggestions)
          deliver_suggestion_notification(JSON::Any.new(raw_params), params_json, list)
          return
        end
      end
      unless handler
        deliver_raw_session_update(params, params_json)
        return
      end

      begin
        handler.call(update_params)
      rescue ex
        ClientLog.error { "Error in update handler: #{ex.message}" }
      end
    end

    # Replayed history does not offer suggestions to the current composer.
    private def prompt_suggestions_live?(params : Hash(String, JSON::Any)) : Bool
      return false unless sid = params["sessionId"]?.try(&.as_s?)

      @pending_mutex.synchronize do
        !@suggestion_loads.has_value?(sid) && !@subagent_registry.child?(sid)
      end
    end

    # Gives the generic callback the usable list while preserving other envelope fields.
    protected def deliver_suggestion_notification(params : JSON::Any, params_json : String?, suggestions : JSON::Any) : Nil
      if params_json
        params = JSON.parse(replace_session_update_field(params_json, "suggestions", suggestions))
      else
        envelope = params.as_h.dup
        update = envelope["update"].as_h.dup
        update["suggestions"] = suggestions
        envelope["update"] = JSON::Any.new(update)
        params = JSON::Any.new(envelope)
      end
      deliver_raw_notification(Protocol::AgentMethod::SESSION_UPDATE, params)
    rescue JSON::ParseException
      # Other fields can still be outside the generic callback's numeric range.
    end

    # Adds or replaces an update field while keeping every other original number.
    private def replace_session_update_field(params_json : String, name : String, value : JSON::Any) : String
      pull = JSON::PullParser.new(params_json)
      JSON.build do |json|
        json.max_nesting = pull.max_nesting
        json.object do
          pull.read_object do |key|
            if key == "update"
              json.field(key) do
                json.object do
                  json.field(name, value)
                  pull.read_object do |field|
                    if field == name
                      pull.skip
                    else
                      json.field(field) { pull.read_raw(json) }
                    end
                  end
                end
              end
            else
              json.field(key) { pull.read_raw(json) }
            end
          end
        end
      end
    end

    # Tracks child session state before dispatching the application callback.
    private def observe_subagent_update(registry : SubagentRegistry, params : Protocol::SessionUpdateParams) : Protocol::SessionUpdateParams?
      pending = @pending_mutex.synchronize do
        return if @disconnected

        sid = params.session_id
        params.before_load_response = params.before_load_response? || registry.replaying?(sid)
        case update = params.update
        when Protocol::SubagentUpdate
          return unless registry.announce(sid, update)

          @cursor_registry.try(&.include_child(sid, update.session_id))
          state = update.state
          if state && state.state == "idle" && state.stop_reason == "cancelled" && registry.current_updates?(update.session_id)
            claim_session_inputs([update.session_id], elicitations: true)
          end
        when Protocol::ConfigOptionUpdate
          registry.update_config(sid, update.typed_config_options)
          nil
        end
      end
      answer_cancelled_session_inputs(pending) if pending
      params
    end

    # Tracks announced IDs even for raw handlers so an unknown removal has no effect.
    protected def track_plan_operation(session_id : String, update : Protocol::SessionUpdate | Protocol::V2::PlanUpdate) : Bool
      @pending_mutex.synchronize do
        return false if @disconnected

        plan_id = update.is_a?(Protocol::V2::PlanUpdate) ? update.plan.plan_id : nil
        order = v2_wire? ? plan_update_order(session_id, plan_id) : 0_u64
        return false unless order

        case update
        when Protocol::IdentifiedPlanUpdate, Protocol::V2::PlanUpdate
          ids = @plan_ids[session_id] ||= {} of String => UInt64
          ids[update.plan.plan_id] = order
        when Protocol::PlanRemovedUpdate
          return false unless ids = @plan_ids[session_id]?
          return false unless ids.delete(update.plan_id)

          if ids.empty?
            @plan_ids.delete(session_id)
            @early_plan_sessions.delete(session_id)
          end
        end
        true
      end
    end

    # Tracks only sessions whose update scope is attached, attaching, or being allocated.
    private def plan_update_order(session_id : String, plan_id : String?) : UInt64?
      registry = @subagent_registry
      if order = registry.plan_update_order(session_id)
        return order
      end
      return unless registry.accepts_early_plan_updates?(session_id)
      return 0_u64 if @early_plan_sessions.includes?(session_id) && (!plan_id || @plan_ids[session_id].has_key?(plan_id))
      return unless plan_id && session_id.bytesize.to_i64 + plan_id.bytesize <= MAX_EARLY_PLAN_ID_SIZE
      return unless @early_plan_sessions.sum { |sid| @plan_ids[sid].size } < MAX_EARLY_PLAN_IDS

      @early_plan_sessions.add(session_id)
      0_u64
    end

    private def settle_early_plan_sessions : Nil
      return if @early_plan_sessions.empty?

      registry = @subagent_registry
      creating = registry.creating_session?
      @early_plan_sessions.reject! do |sid|
        if order = registry.plan_update_order(sid)
          @plan_ids[sid]?.try(&.transform_values! { order })
          true
        elsif !creating
          @plan_ids.delete(sid)
          true
        else
          false
        end
      end
    end

    # Removes plans from the retired attachment while keeping any newer replay.
    private def retire_plan_ids(session_id : String, order : UInt64?) : Nil
      if order && (ids = @plan_ids[session_id]?)
        ids.reject! { |_, updated| updated < order }
        @plan_ids.delete(session_id) if ids.empty?
      else
        @plan_ids.delete(session_id)
      end
      @early_plan_sessions.delete(session_id)
    end

    # Claims a completion once, or defers it until the user has accepted the URL.
    private def handle_elicitation_complete(params : JSON::Any?, params_json : String?) : Nil
      typed = begin
        Protocol::CompleteElicitationParams.from_json(params_json || params.to_json)
      rescue JSON::ParseException
        return
      end
      raw_params = params_json ? parse_completion_projection(params_json) : params
      completion = ElicitationCompletion.new(typed, raw_params)
      deliver = @pending_mutex.synchronize do
        next false unless elicitation = @url_elicitations[typed.elicitation_id]?
        if elicitation.accepted?
          @url_elicitations.delete(typed.elicitation_id)
          true
        else
          elicitation.completion ||= completion
          false
        end
      end
      deliver_elicitation_completion(completion) if deliver
    end

    private def parse_completion_projection(json : String) : JSON::Any?
      JSON.parse(json)
    rescue JSON::ParseException
      nil
    end

    private def deliver_elicitation_completion(completion : ElicitationCompletion) : Nil
      if handler = @on_elicitation_complete
        handler.call(completion.typed)
      elsif params = completion.params
        deliver_raw_notification(Protocol::ClientMethod::ELICITATION_COMPLETE, params)
      end
    rescue ex
      ClientLog.error { "Error in elicitation/complete handler: #{ex.message}" }
    end

    # Delivers advertised authentication status updates in receive order.
    private def handle_auth_status_update(params : JSON::Any?, params_json : String?) : Nil
      if (handler = @on_auth_status_update) && @pending_mutex.synchronize { @auth_status_supported }
        wire = params_json || params.try { |value| Protocol::WireFrame.encode(value) }
        if wire && (update = Protocol::AuthStatusUpdateParams.from_json(wire) rescue nil)
          handler.call(update)
          return
        end
      end
      return unless @on_notification && raw_notification_representable?(params_json)

      deliver_raw_notification(Protocol::ClientMethod::AUTH_STATUS_UPDATE, params)
    rescue ex
      ClientLog.error { "Error in auth/status_update handler: #{ex.class}" }
    end

    # Passes a notification to the generic `on_notification` callback, if one
    # is registered. Handler errors are logged, never propagated — a throwing
    # callback must not count against the dispatcher's corruption budget.
    private def deliver_raw_notification(method_name : String, params : JSON::Any?) : Nil
      return unless fallback = @on_notification

      begin
        fallback.call(method_name, params)
      rescue ex
        ClientLog.error { "Error in notification handler: #{ex.message}" }
      end
    end
  end
end
