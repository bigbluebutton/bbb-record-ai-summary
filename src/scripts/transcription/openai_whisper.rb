#!/usr/bin/env ruby
# encoding: UTF-8
#
# openai_whisper.rb — Transcribe an audio file using the OpenAI Whisper API (whisper-1).
#
# Deploy as transcribe.rb in the transcription lib dir:
#   cp src/scripts/transcription/openai_whisper.rb \
#      /usr/local/bigbluebutton/core/lib/transcription/transcribe.rb
#   chmod +x /usr/local/bigbluebutton/core/lib/transcription/transcribe.rb
#
# Called by transcribe_audio.rb as:
#   transcribe.rb <audio_file> <output_json_file> <events_xml_file>
#
# Config file (same directory as this script):
#   transcription.yml — must contain openai.api_key
#
# Environment variables override config file values:
#   OPENAI_API_KEY                  — API key
#   OPENAI_LANGUAGE                 — BCP-47 language code (e.g. "pt", "es"); omit for auto-detection
#   WHISPER_TEMPERATURE             — sampling temperature (default 0.0)
#   WHISPER_PROMPT                  — prompt string sent to the Whisper API (optional)
#   WHISPER_NO_SPEECH_THRESHOLD     — reject segments with no_speech_prob above this (default: disabled)
#   WHISPER_QUALITY_SCORE_THRESHOLD — composite quality score minimum (default 0.4)
#   WHISPER_KNOWN_SPEAKER_NAMES     — comma-separated list of known speaker names for diarization
#                                     (e.g. "Alice,Bob,Carol"); maps to known_speaker_names[] in the API
#
# Response format (openai.response_format in transcription.yml, or the
# OPENAI_RESPONSE_FORMAT environment variable; OPENAI_MODEL overrides the model
# of the selected format):
#   verbose_json (default): uses openai.model (default whisper-1). Returns
#                  timestamped segments and accepts a prompt. Behavior unchanged.
#   json:          uses openai.text_model (default gpt-transcribe). These models
#                  return only the text of each request, so every speech chunk
#                  becomes one segment carrying the chunk's own offsets from
#                  events.xml. This fits LiveKit recordings, where every
#                  microphone has its own track and is already cut into short
#                  talking cues, so per-sentence timestamps are not needed.
#                  On those per-microphone tracks whisper-1 often invents text
#                  on open microphones with background noise (subtitle credits,
#                  "Thank you", short filler words); gpt-transcribe returns empty
#                  text instead. No prompt and no temperature are sent in this
#                  mode: with these models a prompt (names, context or the
#                  previous chunk) makes them invent dialogue on silent chunks.
#
# OpenAI Whisper API file size limit: 25 MB per request.
# Audio is split into per-speech chunks via events.xml before sending.
#
# Output format (as expected by transcribe_audio.rb):
#   {
#     "transcription": [
#       { "offsets": { "from": <ms>, "to": <ms> }, "text": "..." },
#       ...
#     ]
#   }
#

require 'net/http'
require 'open3'
require 'uri'
require 'json'
require 'yaml'
require 'logger'
require 'fileutils'
require_relative 'transcription_utils'

DEFAULT_MODEL = 'whisper-1'.freeze
MAX_BYTES     = 25 * 1024 * 1024  # OpenAI hard limit per request
# Audio formats a chunk can be uploaded in. FLAC is lossless and about half
# the size of the 16 kHz WAV the chunks are cut as; Ogg/Opus is about a tenth.
UPLOAD_FORMATS = {
  'wav'  => nil,
  'flac' => ['-c:a', 'flac'],
  'ogg'  => ['-c:a', 'libopus', '-b:a', '32k', '-application', 'voip']
}.freeze
DEFAULT_UPLOAD_FORMAT = 'flac'.freeze
# How far from an even cut point to look for a pause to cut in.
SPLIT_SEARCH_MS = 10_000

# Only diarizing transcription models (e.g. gpt-4o-transcribe-diarize) accept and
# act on known_speaker_names[]. whisper-1 and the gpt-4o-*-transcribe models
# currently ignore the field, but sending unknown parameters is fragile — gate it
# on real support so a future stricter API (or a stricter proxy) does not 400.
def diarization_model?(model)
  model.to_s.include?('diarize')
end

DEFAULT_TEXT_MODEL = 'gpt-transcribe'.freeze

# verbose_json returns the detected language as a full lowercase name
# ("english"). Map common names to ISO 639-1 so downstream summarization gets a
# usable language hint. Unknown names return nil rather than a wrong guess.
WHISPER_LANG_TO_ISO = {
  'english' => 'en', 'french' => 'fr', 'spanish' => 'es', 'portuguese' => 'pt',
  'german' => 'de', 'italian' => 'it', 'dutch' => 'nl', 'russian' => 'ru',
  'chinese' => 'zh', 'japanese' => 'ja', 'korean' => 'ko', 'arabic' => 'ar',
  'hindi' => 'hi', 'polish' => 'pl', 'turkish' => 'tr', 'ukrainian' => 'uk',
  'swedish' => 'sv', 'norwegian' => 'no', 'danish' => 'da', 'finnish' => 'fi',
  'greek' => 'el', 'czech' => 'cs', 'romanian' => 'ro', 'hungarian' => 'hu',
  'catalan' => 'ca', 'galician' => 'gl', 'basque' => 'eu'
}.freeze

def whisper_language_to_iso(name)
  return nil if name.nil?
  key = name.to_s.strip.downcase
  key = key[0, 2] if key.match?(/\A[a-z]{2}[-_]/)   # region code: "pt-br" -> "pt"
  return key if key.length == 2   # already an ISO code
  WHISPER_LANG_TO_ISO[key]
end

# Default quality filter parameters
DEFAULT_TEMPERATURE          = 0.0
DEFAULT_NO_SPEECH_THRESHOLD  = 1.0   # 1.0 = disabled; lower to reject high-no-speech-prob segments
DEFAULT_QUALITY_SCORE_THRESHOLD = 0.35

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def die(msg)
  if $logger
    $logger.error(msg)
    $stdout.puts "[ERROR] #{msg}"
  else
    $stderr.puts "ERROR: #{msg}"
  end
  exit 1
end

def info(msg)
  if $logger
    $logger.info(msg)
    $stdout.puts "[INFO ] #{msg}"
  else
    $stderr.puts "INFO : #{msg}"
  end
end

def log_warn(msg)
  if $logger
    $logger.warn(msg)
    $stdout.puts "[WARN ] #{msg}"
  else
    $stderr.puts "WARN : #{msg}"
  end
end

# Non-fatal failures, so an API outage is visible to severity-based alerting.
def log_error(msg)
  if $logger
    $logger.error(msg)
    $stdout.puts "[ERROR] #{msg}"
  else
    $stderr.puts "ERROR: #{msg}"
  end
end

# Upload size limit. OPENAI_MAX_UPLOAD_BYTES lowers it, to exercise the
# splitting of long chunks without half an hour of audio.
def max_upload_bytes
  override = ENV['OPENAI_MAX_UPLOAD_BYTES'].to_i
  override.positive? ? [override, MAX_BYTES].min : MAX_BYTES
end

def run_ffmpeg(*args)
  system('ffmpeg', '-y', '-nostdin', *args, %i[out err] => '/dev/null')
end

# Writes +wav_path+ (or the slice from_ms..to_ms of it) in +format+ next to it.
# Returns the new path, or nil when ffmpeg fails.
def encode_for_upload(wav_path, format, from_ms: nil, to_ms: nil, suffix: '')
  codec = UPLOAD_FORMATS[format]
  slice = from_ms ? ['-ss', (from_ms / 1000.0).to_s, '-t', ((to_ms - from_ms) / 1000.0).to_s] : []
  return wav_path if codec.nil? && slice.empty?

  out = "#{wav_path.sub(/\.[^.\/]+\z/, '')}#{suffix}.#{format}"
  ok = run_ffmpeg(*slice, '-i', wav_path, '-ar', '16000', '-ac', '1', *(codec || ['-c:a', 'pcm_s16le']), out)
  ok && File.exist?(out) && File.size(out).positive? ? out : nil
end

# The middle of the pause nearest to +at_ms+ in +wav_path+, searched within
# +search_ms+ on each side, so a long chunk is cut between words when it can
# be. Returns +at_ms+ when there is no pause nearby.
def nearest_pause_ms(wav_path, at_ms, search_ms = SPLIT_SEARCH_MS)
  return at_ms unless search_ms.positive?

  from_ms = [at_ms - search_ms, 0].max
  out, = Open3.capture2e('ffmpeg', '-nostdin', '-ss', (from_ms / 1000.0).to_s, '-t', (2 * search_ms / 1000.0).to_s,
                         '-i', wav_path, '-af', 'silencedetect=noise=-35dB:d=0.25', '-f', 'null', '-')
  starts = out.scan(/silence_start: (-?[\d.]+)/).flatten.map(&:to_f)
  ends   = out.scan(/silence_end: ([\d.]+)/).flatten.map(&:to_f)
  pauses = starts.zip(ends).filter_map { |a, b| b && from_ms + ((a + b) / 2 * 1000).round }
  pauses.min_by { |ms| (ms - at_ms).abs } || at_ms
rescue StandardError
  at_ms
end

# The files to upload for one WAV chunk of +duration_ms+: the whole chunk in
# +format+ when that fits the upload limit, otherwise consecutive pieces of it,
# cut at pauses. Returns [{ path:, offset_ms:, duration_ms: }] (offsets within
# the chunk) or nil when the chunk cannot be made to fit.
def upload_parts(wav_path, duration_ms, format)
  whole = encode_for_upload(wav_path, format)
  if whole.nil?
    log_warn "Could not encode chunk as #{format}; uploading WAV"
    whole = wav_path
    format = 'wav'
  end
  return [{ path: whole, offset_ms: 0, duration_ms: duration_ms }] if File.size(whole) <= max_upload_bytes

  count = (File.size(whole) / (max_upload_bytes * 0.9)).ceil
  4.times do |attempt|
    # Look for a pause no further than a quarter of a piece from the even cut,
    # so the pieces stay close to the same size; the last attempt cuts evenly.
    search_ms = attempt == 3 ? 0 : [SPLIT_SEARCH_MS, duration_ms / count / 4].min
    cuts = (1...count).map { |i| nearest_pause_ms(wav_path, duration_ms * i / count, search_ms) }
    bounds = ([0] + cuts + [duration_ms]).uniq.sort
    parts = bounds.each_cons(2).each_with_index.map do |(from, to), i|
      path = encode_for_upload(wav_path, format, from_ms: from, to_ms: to, suffix: format('_part%02d', i))
      path && { path: path, offset_ms: from, duration_ms: to - from }
    end
    return parts if parts.all? && parts.all? { |part| File.size(part[:path]) <= max_upload_bytes }

    count *= 2
  end
  nil
end

# Transcribes one WAV chunk: uploads it compressed, in pieces when it is over
# the upload limit, and returns one result in the shape of call_openai. A long
# chunk used to be skipped; now every part of it is sent.
def transcribe_chunk(wav_path, api_key, language, http, upload_format:, chunk_offset_ms:, chunk_duration_ms:,
                     prompt: nil, **options)
  parts = upload_parts(wav_path, chunk_duration_ms, upload_format)
  if parts.nil?
    log_warn "Chunk at #{chunk_offset_ms}ms could not be split under the upload limit: counted as failed"
    return { segments: [], raw_count: 0, sum_logprob: 0.0, sum_no_speech_prob: 0.0, api_error: true, detected_language: nil }
  end
  info "  → long chunk: uploading in #{parts.size} parts" if parts.size > 1

  merged = { segments: [], raw_count: 0, sum_logprob: 0.0, sum_no_speech_prob: 0.0, api_error: false, detected_language: nil }
  part_prompt = prompt
  parts.each do |part|
    result = call_openai(part[:path], api_key, language, http,
                         chunk_offset_ms: chunk_offset_ms + part[:offset_ms],
                         chunk_duration_ms: part[:duration_ms], prompt: part_prompt, **options)
    merged[:segments].concat(result[:segments])
    merged[:raw_count]          += result[:raw_count]
    merged[:sum_logprob]        += result[:sum_logprob]
    merged[:sum_no_speech_prob] += result[:sum_no_speech_prob]
    merged[:api_error]         ||= result[:api_error]
    merged[:detected_language] ||= result[:detected_language]
    # The next part continues mid-speech: give it the end of this one as context.
    text = result[:segments].map { |seg| seg['text'] }.join(' ').strip
    part_prompt = [prompt, text[-200..] || text].compact.join(' ') unless text.empty?
  end
  merged
end

# Posts a single audio file (a chunk or a part of one) to the OpenAI Whisper API.
#
# Returns a hash:
#   {
#     segments:           Array,  # accepted segment hashes
#     raw_count:          Integer, # total segments returned by Whisper (before filtering)
#     sum_logprob:        Float,   # sum of avg_logprob across all raw segments
#     sum_no_speech_prob: Float    # sum of no_speech_prob across all raw segments
#   }
def call_openai(wav_path, api_key, language, http, chunk_offset_ms: 0,
                chunk_duration_ms: nil, response_format: 'verbose_json',
                model: DEFAULT_MODEL,
                temperature: DEFAULT_TEMPERATURE, prompt: nil,
                known_speaker_names: nil,
                no_speech_threshold: DEFAULT_NO_SPEECH_THRESHOLD,
                quality_score_threshold: DEFAULT_QUALITY_SCORE_THRESHOLD)
  empty_result = { segments: [], raw_count: 0, sum_logprob: 0.0, sum_no_speech_prob: 0.0,
                   api_error: false, detected_language: nil }

  file_size = File.size(wav_path)
  if file_size > max_upload_bytes
    log_warn "Chunk too large to upload (#{(file_size / 1024.0 / 1024).round(1)} MB) and it could not be split: counted as failed"
    return empty_result.merge(api_error: true)
  end

  fields = [['model', model]]
  fields << ['language', language] if language
  if response_format == 'json'
    fields << %w[response_format json]
  else
    fields << %w[response_format verbose_json]
    fields << ['timestamp_granularities[]', 'segment']
    fields << ['temperature', temperature.to_s]
    fields << ['prompt', prompt] if prompt
  end
  if diarization_model?(model)
    (known_speaker_names || []).each { |name| fields << ['known_speaker_names[]', name] }
  end

  req = Net::HTTP::Post.new('/v1/audio/transcriptions')
  req['Authorization'] = "Bearer #{api_key}"

  # Net::HTTP builds the multipart body and reads the audio from the open
  # file, so the request is sent inside the block.
  response = File.open(wav_path, 'rb') do |audio|
    fields << ['file', audio, { filename: File.basename(wav_path), content_type: 'application/octet-stream' }]
    req.set_form(fields, 'multipart/form-data')
    http.request(req)
  end
  unless response.is_a?(Net::HTTPSuccess)
    log_error "PROVIDER_ERROR OpenAI API HTTP #{response.code}: #{response.body.to_s[0, 200]}"
    return empty_result.merge(api_error: true)
  end

  data        = JSON.parse(response.body)

  if response_format == 'json'
    text = data['text'].to_s.strip
    segments = if text.empty?
                 []
               else
                 [{ 'offsets' => { 'from' => chunk_offset_ms, 'to' => chunk_offset_ms + chunk_duration_ms.to_i },
                    'text' => text }]
               end
    # gpt-transcribe returns the detected languages as ISO 639-1 codes
    # ("languages": [{"code": "pt"}]); the array is empty when the text is empty.
    # It feeds the same majority vote as verbose_json, used when no language is set.
    return { segments: segments, raw_count: segments.size, sum_logprob: 0.0, sum_no_speech_prob: 0.0,
             api_error: false, detected_language: data.dig('languages', 0, 'code') }
  end

  raw_segs    = data['segments'] || []
  raw_count   = raw_segs.size
  sum_logprob         = raw_segs.sum { |s| s['avg_logprob'].to_f }
  sum_no_speech_prob  = raw_segs.sum { |s| s['no_speech_prob'].to_f }

  segments = raw_segs.filter_map do |seg|
    text = seg['text'].to_s.strip
    next if text.empty?

    no_speech_prob    = seg['no_speech_prob'].to_f
    compression_ratio = seg['compression_ratio'].to_f

    next if no_speech_prob > no_speech_threshold

    quality_score = (1 - no_speech_prob) * 0.6 + (1.0 / compression_ratio) * 0.4
    next if quality_score < quality_score_threshold

    {
      'offsets' => {
        'from' => chunk_offset_ms + (seg['start'].to_f * 1000).round,
        'to'   => chunk_offset_ms + (seg['end'].to_f   * 1000).round
      },
      'text' => text
    }
  end

  { segments: segments, raw_count: raw_count,
    sum_logprob: sum_logprob, sum_no_speech_prob: sum_no_speech_prob, api_error: false,
    detected_language: data['language'] }
rescue => e
  info "  → OpenAI call failed: #{e.message}"
  empty_result.merge(api_error: true)
end

# ---------------------------------------------------------------------------
# Arguments & environment
# ---------------------------------------------------------------------------

audio_file  = ARGV[0]
output_json = ARGV[1]
events_xml  = ARGV[2]

die "Usage: openai_whisper.rb <audio_file> <output_json_file> <events_xml_file>" \
  if audio_file.nil? || audio_file.strip.empty? ||
     output_json.nil? || output_json.strip.empty? ||
     events_xml.nil? || events_xml.strip.empty?

die "Audio file not found: #{audio_file}" unless File.exist?(audio_file)
die "Events XML not found: #{events_xml}" unless File.exist?(events_xml)

# Logger setup — mirrors albert_whisper.rb. Without a file logger this script's
# output only reached the parent transcription log via stdout redirection, so
# its lines carried no timestamp, PID, or severity and API failures could not be
# dated.
# meeting_id is derived from the events.xml path: <recording_dir>/raw/<meeting_id>/events.xml
meeting_id = File.basename(File.dirname(File.expand_path(events_xml)))

BBB_LIB_TRANSCRIPTION_DIR = '/usr/local/bigbluebutton/core/lib/transcription'.freeze
BBB_SCRIPTS_DIR           = '/usr/local/bigbluebutton/core/scripts'.freeze
bbb_props_path            = "#{BBB_SCRIPTS_DIR}/bigbluebutton.yml"

log_dir = if File.expand_path(__dir__) == BBB_LIB_TRANSCRIPTION_DIR && File.exist?(bbb_props_path)
  bbb_props = YAML.safe_load(File.read(bbb_props_path)) || {}
  bbb_props['log_dir'] || '/var/log/bigbluebutton'
else
  dev_cfg_path = File.expand_path('../../config/bigbluebutton.yml', __dir__)
  dev_cfg = File.exist?(dev_cfg_path) ? (YAML.safe_load(File.read(dev_cfg_path)) || {}) : {}
  dev_cfg['log_dir'] || File.expand_path('../../../logs', __dir__)
end

FileUtils.mkdir_p(log_dir)
$stdout.sync = true
$logger = Logger.new(File.join(log_dir, "post_archive-transcribe-openai_whisper-#{meeting_id}.log"))
$logger.level = Logger::INFO

TRANSCRIPTION_YML = File.join(__dir__, 'transcription.yml').freeze

# Recursively merges +override+ into +base+, combining nested hashes key-by-key
# so that only the keys present in +override+ are changed.
def deep_merge_hashes(base, override)
  base.merge(override) do |_key, base_val, override_val|
    if base_val.is_a?(Hash) && override_val.is_a?(Hash)
      deep_merge_hashes(base_val, override_val)
    else
      override_val
    end
  end
end

# Loads transcription.yml from +yml_path+ and applies an optional operator
def load_transcription_config(yml_path)
  config = {}
  if File.exist?(yml_path)
    config = YAML.safe_load(File.read(yml_path)) rescue {}
    info "Loaded config from #{yml_path}"
  end

  override_path = '/etc/bigbluebutton/post-archive-transcription.yml'
  if File.exist?(override_path)
    override = YAML.safe_load(File.read(override_path)) rescue {}
    config = deep_merge_hashes(config, override)
    info "Applied config override from #{override_path}"
  end

  config
end

config     = load_transcription_config(TRANSCRIPTION_YML)
openai_cfg = config['openai'] || {}
vad_cfg    = config['vad']    || {}

api_key = ENV['OPENAI_API_KEY'].to_s.strip
api_key = openai_cfg['api_key'].to_s.strip if api_key.empty?
die 'No OpenAI API key found. Set OPENAI_API_KEY or configure openai.api_key in transcription.yml' \
  if api_key.empty?

language = ENV['OPENAI_LANGUAGE'].to_s.strip
language = config['language'].to_s.strip if language.empty?
language = nil if language.empty?

temperature     = (ENV['WHISPER_TEMPERATURE']            || openai_cfg['temperature']             || DEFAULT_TEMPERATURE).to_f
no_speech_threshold = (ENV['WHISPER_NO_SPEECH_THRESHOLD'] || openai_cfg['no_speech_threshold']    || DEFAULT_NO_SPEECH_THRESHOLD).to_f
quality_threshold   = (ENV['WHISPER_QUALITY_SCORE_THRESHOLD'] || openai_cfg['quality_score_threshold'] || DEFAULT_QUALITY_SCORE_THRESHOLD).to_f

prompt = ENV['WHISPER_PROMPT'].to_s.strip
prompt = openai_cfg['prompt'].to_s.strip if prompt.empty?
prompt = nil if prompt.empty?

known_speaker_names_raw = ENV['WHISPER_KNOWN_SPEAKER_NAMES'].to_s.strip
known_speaker_names = if known_speaker_names_raw.empty?
                        nil
                      else
                        known_speaker_names_raw.split(',').map(&:strip).reject(&:empty?).then { |a| a.empty? ? nil : a }
                      end

response_format = ENV['OPENAI_RESPONSE_FORMAT'].to_s.strip.downcase
response_format = openai_cfg['response_format'].to_s.strip.downcase if response_format.empty?
response_format = 'verbose_json' if response_format.empty?
unless %w[verbose_json json].include?(response_format)
  log_warn "Unknown response_format '#{response_format}' (expected verbose_json or json) — using verbose_json"
  response_format = 'verbose_json'
end

upload_format = ENV['OPENAI_UPLOAD_FORMAT'].to_s.strip.downcase
upload_format = openai_cfg['upload_format'].to_s.strip.downcase if upload_format.empty?
upload_format = DEFAULT_UPLOAD_FORMAT if upload_format.empty?
unless UPLOAD_FORMATS.key?(upload_format)
  log_warn "Unknown upload_format '#{upload_format}' (expected #{UPLOAD_FORMATS.keys.join(', ')}) — using #{DEFAULT_UPLOAD_FORMAT}"
  upload_format = DEFAULT_UPLOAD_FORMAT
end

model = ENV['OPENAI_MODEL'].to_s.strip
if response_format == 'json'
  model = openai_cfg['text_model'].to_s.strip if model.empty?
  model = DEFAULT_TEXT_MODEL if model.empty?
else
  model = openai_cfg['model'].to_s.strip if model.empty?
  model = DEFAULT_MODEL if model.empty?
end
info "Model: #{model} (response_format: #{response_format}, upload_format: #{upload_format})"

# json mode never sends a prompt. The scenario wrappers (openai_whisper_main.rb,
# _precise, ...) set WHISPER_PROMPT from the participant names, so say once why
# it has no effect, and keep it out of the metadata.
if response_format == 'json' && prompt
  info "response_format=json: prompt ignored (#{prompt.length} chars)"
  prompt = nil
end

# known_speaker_names only works with diarizing models; drop it otherwise so we
# never send a parameter the model does not support.
if known_speaker_names && !diarization_model?(model)
  info "known_speaker_names provided but model '#{model}' does not support diarization — ignoring"
  known_speaker_names = nil
end

vad_opts = {
  enabled:         vad_cfg['enabled'] == true,
  threshold:       (vad_cfg['speech_threshold'] || 0.05).to_f,
  min_speech_ms:   (vad_cfg['min_speech_ms']    || TranscriptionUtils::VAD_MIN_SPEECH_MS).to_i,
  max_duration_ms: (vad_cfg['max_duration_ms']  || TranscriptionUtils::VAD_MAX_DURATION_MS).to_i,
}

# ---------------------------------------------------------------------------
# Prepare audio chunks via events.xml (VAD filtering applied inside)
# ---------------------------------------------------------------------------

livekit = ENV.fetch('BBB_AUDIO_BACKEND', 'livekit') != 'freeswitch'
result = TranscriptionUtils.prepare_audio_chunks(audio_file, events_xml, livekit: livekit, vad: vad_opts,
                                                 work_dir: TranscriptionUtils.default_work_dir(output_json))
die "Audio conversion failed — ffmpeg is required for non-mp3/wav files." if result.nil?

info "Audio: #{File.basename(audio_file)} (#{(File.size(result[:work_file]) / 1024.0).round(1)} KB)"

chunks = result[:chunks]

if chunks.empty?
  TranscriptionUtils.cleanup_chunks(result[:chunks_dir], result[:temp_wav])
  empty_config = {
    'model'                   => model,
    'language'                => language,
    'temperature'             => temperature,
    'quality_score_threshold' => quality_threshold
  }
  empty_config['no_speech_threshold'] = no_speech_threshold if no_speech_threshold != DEFAULT_NO_SPEECH_THRESHOLD
  empty_config['prompt'] = prompt if prompt
  empty_config['known_speaker_names'] = known_speaker_names if known_speaker_names
  empty_output = { 'transcription' => [] }
  empty_output['language'] = language if language
  empty_output['metadata'] = {
    'config'          => empty_config,
    'quality_metrics' => {
      'total_chunks' => 0, 'accepted_chunks' => 0, 'rejected_chunks' => 0,
      'total_words' => 0, 'avg_logprob' => nil, 'avg_no_speech_prob' => nil,
      'coverage_ratio' => nil,
      'silence_hallucination_count' => 0, 'repetition_score' => 0.0, 'known_phrase_hits' => []
    }
  }
  File.write(output_json, JSON.pretty_generate(empty_output))
  info "Written 0 segment(s) to #{File.basename(output_json)}"
  exit 0
end

info "Chunks: #{chunks.size}"

# ---------------------------------------------------------------------------
# HTTP connection (shared across all chunks)
# ---------------------------------------------------------------------------

uri  = URI('https://api.openai.com/v1/audio/transcriptions')
http = Net::HTTP.new(uri.host, uri.port)
http.use_ssl      = true
http.open_timeout = 30
http.read_timeout = 600

# ---------------------------------------------------------------------------
# Transcribe each chunk
# ---------------------------------------------------------------------------

segments             = []
total_chunks         = chunks.size
accepted_chunk_count = 0
api_error_chunks     = 0
raw_segment_total    = 0
sum_logprob          = 0.0
sum_no_speech_prob   = 0.0
detected_languages   = []
rolling_context      = nil   # tail of the previous chunk's transcript

# Max characters of previous-chunk text to carry forward as Whisper prompt
# context, so terminology and mid-sentence continuations survive chunk splits.
ROLLING_CONTEXT_CHARS = 200

http.start do |conn|
  chunks.each_with_index do |chunk_info, i|
    info "Chunk #{i + 1}/#{chunks.size}: #{chunk_info[:from_ms]}ms – #{chunk_info[:to_ms]}ms"

    # Vocabulary/name prompt first, then the previous chunk's tail last so it sits
    # immediately before the current audio (Whisper treats the prompt as the
    # preceding transcript).
    effective_prompt = [prompt, rolling_context].compact.map(&:strip).reject(&:empty?).join(' ')
    effective_prompt = nil if effective_prompt.empty?

    result_chunk = transcribe_chunk(
      chunk_info[:path], api_key, language, conn,
      upload_format:           upload_format,
      model:                   model,
      chunk_offset_ms:         chunk_info[:from_ms],
      chunk_duration_ms:       chunk_info[:to_ms] - chunk_info[:from_ms],
      response_format:         response_format,
      temperature:             temperature,
      prompt:                  effective_prompt,
      known_speaker_names:     known_speaker_names,
      no_speech_threshold:     no_speech_threshold,
      quality_score_threshold: quality_threshold
    )
    info "  → #{result_chunk[:segments].size} segment(s) (#{result_chunk[:raw_count]} raw)"
    if chunk_info[:speaker_ids]
      result_chunk[:segments].each { |s| s['speaker_ids'] = chunk_info[:speaker_ids] }
    elsif chunk_info[:speaker_id]
      result_chunk[:segments].each { |s| s['speaker_id'] = chunk_info[:speaker_id] }
    end
    segments.concat(result_chunk[:segments])
    accepted_chunk_count += 1 if result_chunk[:segments].any?
    api_error_chunks     += 1 if result_chunk[:api_error]
    raw_segment_total    += result_chunk[:raw_count]
    sum_logprob          += result_chunk[:sum_logprob]
    sum_no_speech_prob   += result_chunk[:sum_no_speech_prob]
    detected_languages   << result_chunk[:detected_language] if result_chunk[:detected_language]

    chunk_text = result_chunk[:segments].map { |s| s['text'] }.join(' ').strip
    rolling_context = chunk_text[-ROLLING_CONTEXT_CHARS..] || chunk_text unless chunk_text.empty?
  end
end

# Majority-vote the detected language across chunks and map to ISO 639-1.
# Log the distribution: chunks whose language differs from the majority are a
# useful hallucination signal.
detected_iso = nil
unless detected_languages.empty?
  tally = detected_languages.tally
  majority_name = tally.max_by { |_, c| c }&.first
  detected_iso  = whisper_language_to_iso(majority_name)
  info "Detected language distribution: #{tally.inspect} → majority '#{majority_name}' (ISO: #{detected_iso || 'unknown'})"
end

# ---------------------------------------------------------------------------
# Cleanup & output
# ---------------------------------------------------------------------------

TranscriptionUtils.cleanup_chunks(result[:chunks_dir], result[:temp_wav])

config_block = {
  'model'                   => model,
  'response_format'         => response_format,
  'language'                => language,
  'temperature'             => temperature,
  'quality_score_threshold' => quality_threshold
}
config_block['no_speech_threshold'] = no_speech_threshold if no_speech_threshold != DEFAULT_NO_SPEECH_THRESHOLD
config_block['prompt'] = prompt if prompt
config_block['known_speaker_names'] = known_speaker_names if known_speaker_names

avg_logprob        = raw_segment_total > 0 ? (sum_logprob        / raw_segment_total).round(4) : nil
avg_no_speech_prob = raw_segment_total > 0 ? (sum_no_speech_prob / raw_segment_total).round(4) : nil
total_words        = segments.sum { |s| s['text'].split.size }

quality_metrics = {
  'total_chunks'                => total_chunks,
  'accepted_chunks'             => accepted_chunk_count,
  'rejected_chunks'             => total_chunks - accepted_chunk_count,
  'total_words'                 => total_words,
  'avg_logprob'                 => avg_logprob,
  'avg_no_speech_prob'          => avg_no_speech_prob,
  'coverage_ratio'              => total_chunks > 0 ? (accepted_chunk_count.to_f / total_chunks).round(4) : nil,
  # Phase 3 & 4 — computed by transcription_utils.rb in a future phase
  'silence_hallucination_count' => 0,
  'repetition_score'            => 0.0,
  'known_phrase_hits'           => []
}

# Prefer the explicitly configured language; otherwise fall back to the detected one.
effective_language = language || detected_iso

output = { 'transcription' => segments }
output['language'] = effective_language if effective_language
output['metadata'] = { 'config' => config_block, 'quality_metrics' => quality_metrics }

File.write(output_json, JSON.pretty_generate(output))
info "Written #{segments.size} segment(s) to #{File.basename(output_json)}"

# Fail loud: when a meaningful fraction of chunks failed with API errors (auth,
# rate limit, 5xx), exit non-zero so transcribe_audio.rb retries the whole file
# instead of silently accepting a truncated or empty transcript.
if total_chunks > 0 && api_error_chunks >= (total_chunks / 2.0).ceil
  log_error "ERROR: #{api_error_chunks}/#{total_chunks} chunk(s) failed with API errors — exiting 1 to trigger retry"
  exit 1
end
