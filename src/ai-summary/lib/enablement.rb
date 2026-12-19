# frozen_string_literal: false

# Whether a meeting gets an ai-summary. One rule for the transcription hook
# and the process stage.

# Whether this meeting gets an ai-summary: the bbb-ai-summary-enabled meeting
# metadata (meta_bbb-ai-summary-enabled=true|false on create) when present,
# else the enabled_by_default setting. The same rule runs in the
# post_archive transcription hook, so a meeting switched off costs nothing.
AI_SUMMARY_ENABLED_META = 'bbb-ai-summary-enabled'.freeze

def ai_summary_enabled?(meeting_metadata, format_props, logger)
  default = format_props.fetch('enabled_by_default', true) != false
  value = meeting_metadata[AI_SUMMARY_ENABLED_META].to_s.strip.downcase
  case value
  when '' then default
  when 'true', '1', 'yes', 'on' then true
  when 'false', '0', 'no', 'off' then false
  else
    logger.warn("Ignoring #{AI_SUMMARY_ENABLED_META}=#{value.inspect} (expected true or false); enabled_by_default=#{default}")
    default
  end
end
