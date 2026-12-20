# frozen_string_literal: false

# Stage metrics shared by the transcription hook and the process and publish
# scripts: one logfmt line per stage, tagged with a run id.

# --- Metrics ----------------------------------------------------------------
# Per-meeting logs are appended across reruns, so durations derived by
# differencing timestamps are unreliable. Instead every stage emits one
# self-contained logfmt line tagged with a run_id. Stock Ruby Logger prefixes
# each line, so logfmt (not JSON) is used: it survives the prefix and parses
# with a Loki/Promtail `logfmt` stage or plain grep/awk.
#
#   AI_SUMMARY_METRICS v=1 stage=process meeting_id=… run_id=… process_ms=10412 …

# Identifies one execution of this script.
def ai_summary_run_id
  $ai_summary_run_id ||= "#{(Time.now.utc.to_f * 1000).to_i}-#{Process.pid}"
end

def ai_summary_monotonic_ms
  (Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1000).round
end

# Renders key=value pairs, quoting anything that isn't a bare token. Nil and
# empty values are dropped so consumers never see a fabricated zero.
def ai_summary_logfmt(fields)
  fields.reject { |_k, v| v.nil? || v.to_s.empty? }.map do |key, value|
    text = value.to_s
    text.match?(/\A[\w.:+-]+\z/) ? "#{key}=#{text}" : "#{key}=#{text.inspect}"
  end.join(' ')
end

def emit_ai_summary_metrics(logger, fields)
  logger.info("AI_SUMMARY_METRICS v=1 #{ai_summary_logfmt(fields)}")
end
