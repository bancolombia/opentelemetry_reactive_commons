defmodule OpentelemetryReactiveCommons do
  @moduledoc """
  OpentelemetryReactiveCommons uses [telemetry](https://hexdocs.pm/telemetry/) handlers to
  create `OpenTelemetry` spans.

  ## Usage

  In your application start:

      def start(_type, _args) do
        OpentelemetryReactiveCommons.setup()

        # ...
      end

  """

  alias OpenTelemetry.SemConv.Incubating.MessagingAttributes
  require OpenTelemetry.Tracer

  @messaging_operation_send "send"
  @messaging_operation_process "process"
  @messaging_system "rabbitmq"
  @span_name_publish "PUBLISH"
  @span_name_consume "CONSUME"

  @typedoc "Setup options"
  @type opts :: []

  @doc """
  Initializes and configures the telemetry handlers.
  """
  @spec setup(opts()) :: :ok
  def setup(_opts \\ []) do
    set_client_id()

    :telemetry.attach(
      {__MODULE__, :message_sent},
      [:async, :message, :sent],
      &__MODULE__.handle_message_sent/4,
      :no_config
    )

    :telemetry.attach(
      {__MODULE__, :message_received},
      [:async, :message, :start],
      &__MODULE__.handle_message_received/4,
      :no_config
    )

    :telemetry.attach(
      {__MODULE__, :message_processed},
      [:async, :message, :completed],
      &__MODULE__.handle_message_processed/4,
      :no_config
    )

    :telemetry.attach(
      {__MODULE__, :message_replied},
      [:async, :message, :replied],
      &__MODULE__.handle_message_replied/4,
      :no_config
    )
  end

  @doc false
  def handle_message_received(_event, _measurements, event, _config) do
    attributes =
      %{
        MessagingAttributes.messaging_operation_type() => @messaging_operation_process,
        MessagingAttributes.messaging_system() => @messaging_system,
        MessagingAttributes.messaging_destination_name() => event.msg.meta.exchange,
        MessagingAttributes.messaging_destination_temporary() => !event.msg.meta.persistent,
        MessagingAttributes.messaging_message_id() => event.msg.meta.message_id,
        MessagingAttributes.messaging_rabbitmq_destination_routing_key() =>
          event.msg.meta.routing_key,
        MessagingAttributes.messaging_consumer_group_name() => event.msg.meta.app_id,
        MessagingAttributes.messaging_client_id() => client_id()
      }

    :otel_propagator_text_map.extract(map_headers(event.msg.meta.headers))

    span_ctx =
      OpenTelemetry.Tracer.start_span(@span_name_consume, %{
        kind: :consumer,
        attributes: attributes
      })

    OpenTelemetry.Tracer.set_current_span(span_ctx)
  end

  @doc false
  def handle_message_processed(_event, _measurements, event, _config) do
    if event.result !== "success" do
      OpenTelemetry.Tracer.set_status(OpenTelemetry.status(:error, event.result))
    end

    OpenTelemetry.Tracer.end_span()
  end

  @doc false
  def handle_message_replied(_event, _measurements, event, _config) do
    attributes =
      %{
        MessagingAttributes.messaging_operation_type() => @messaging_operation_process,
        MessagingAttributes.messaging_system() => @messaging_system,
        MessagingAttributes.messaging_destination_name() => event.meta.exchange,
        MessagingAttributes.messaging_destination_temporary() => !event.meta.persistent,
        MessagingAttributes.messaging_message_id() => event.meta.message_id,
        MessagingAttributes.messaging_rabbitmq_destination_routing_key() =>
          event.meta.routing_key,
        MessagingAttributes.messaging_consumer_group_name() => event.meta.app_id,
        MessagingAttributes.messaging_client_id() => client_id()
      }

    :otel_propagator_text_map.extract(map_headers(event.meta.headers))

    span_ctx =
      OpenTelemetry.Tracer.start_span(@span_name_consume, %{
        kind: :consumer,
        attributes: attributes
      })

    if event.result !== :ok do
      OpenTelemetry.Span.set_status(
        span_ctx,
        OpenTelemetry.status(:error, format_error(event.result))
      )
    end

    OpenTelemetry.Span.end_span(span_ctx)
  end

  @doc false
  def handle_message_sent(_event, measurements, meta, _config) do
    duration = measurements.duration
    end_time = :opentelemetry.timestamp()
    start_time = end_time - duration

    attributes =
      %{
        MessagingAttributes.messaging_operation_type() => @messaging_operation_send,
        MessagingAttributes.messaging_system() => @messaging_system,
        MessagingAttributes.messaging_destination_name() => meta.exchange,
        MessagingAttributes.messaging_destination_temporary() => !meta.options[:persistent],
        MessagingAttributes.messaging_message_id() => meta.options[:message_id],
        MessagingAttributes.messaging_rabbitmq_destination_routing_key() => meta.routing_key,
        MessagingAttributes.messaging_consumer_group_name() => meta.options[:app_id],
        MessagingAttributes.messaging_client_id() => client_id()
      }

    parent_context = OpentelemetryProcessPropagator.fetch_ctx(meta.caller)

    span_opts = %{
      start_time: start_time,
      kind: :producer,
      attributes: attributes
    }

    case parent_context do
      :undefined ->
        record_publish_span(meta, span_opts)

      ctx ->
        token = OpenTelemetry.Ctx.attach(ctx)

        try do
          record_publish_span(meta, span_opts)
        after
          OpenTelemetry.Ctx.detach(token)
        end
    end
  end

  defp record_publish_span(meta, span_opts) do
    s = OpenTelemetry.Tracer.start_span(@span_name_publish, span_opts)

    if meta[:result] !== :ok do
      OpenTelemetry.Span.set_status(s, OpenTelemetry.status(:error, format_error(meta.result)))
    end

    OpenTelemetry.Span.end_span(s)
  end

  defp client_id do
    Application.get_env(:opentelemetry_reactive_commons, :client_id)
  end

  defp set_client_id do
    {:ok, hostname} = :inet.gethostname()
    client_id = to_string(hostname)

    Application.put_env(:opentelemetry_reactive_commons, :client_id, client_id)
  end

  defp format_error({:error, reason}), do: inspect(reason)
  defp format_error(reason), do: inspect(reason)

  defp map_headers(headers) do
    Enum.map(headers, fn {k, _y, v} -> {k, v} end)
  end

  defmodule Utils do
    @moduledoc """
    Utils module for OpentelemetryReactiveCommons.

    Helps to propagate headers from the parent process to the child remote process.
    """
    @spec inject(headers :: [{String.t(), term}], from :: GenServer.from()) :: [
            {String.t(), term}
          ]
    def inject(headers, {pid, _}) do
      parent_context = OpentelemetryProcessPropagator.fetch_ctx(pid)
      OpenTelemetry.Ctx.attach(parent_context)
      inject_header(headers, :otel_propagator_text_map.inject([]))
    end

    defp inject_header(headers, []), do: headers

    defp inject_header(headers, [{key, value}]) do
      [{key, :longstr, value} | headers]
    end
  end
end
