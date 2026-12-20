# frozen_string_literal: false

# The AI_SUMMARY_ERROR log line: one line per failure, saying whether the
# provider or this module is at fault.

require_relative 'metrics'
require_relative 'llm_client'

# One line per failure, carrying the answer to "is this the provider or us?".
# Provider/model come from the last recorded LLM call (which is recorded even
# when the call fails); they are simply omitted if the failure happened before
# any call was attempted, e.g. a bad API key.
def emit_ai_summary_error(logger, stage:, phase:, meeting_id:, error:, provider: nil, model: nil)
  kind = LLMClient::Base.classify(error)
  status = error.respond_to?(:http_status) ? error.http_status : nil
  last_call = LLMClient::Base.call_log.last
  provider ||= error.respond_to?(:provider) ? error.provider : nil
  provider ||= last_call && last_call[:provider]
  model ||= last_call && last_call[:model]
  logger.error("AI_SUMMARY_ERROR v=1 " + ai_summary_logfmt(
    stage: stage, phase: phase, meeting_id: meeting_id, run_id: ai_summary_run_id,
    kind: kind, provider: provider, model: model, http_status: status,
    error_class: error.class.name, msg: error.message.to_s[0, 300]
  ))
  # A provider fault is explained by its status and body; a module fault needs
  # the code path, so only that case pays for a backtrace.
  error.backtrace&.first(10)&.each { |line| logger.error("  #{line}") } if kind == 'MODULE_ERROR'
  kind
end
