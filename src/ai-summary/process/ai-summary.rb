# Set encoding to utf-8
# encoding: UTF-8

#
# BigBlueButton open source conferencing system - http://www.bigbluebutton.org/
#
# Copyright (c) 2019 BigBlueButton Inc. and by respective authors (see below).
#
# This program is free software; you can redistribute it and/or modify it under the
# terms of the GNU Lesser General Public License as published by the Free Software
# Foundation; either version 3.0 of the License, or (at your option) any later
# version.
#
# BigBlueButton is distributed in the hope that it will be useful, but WITHOUT ANY
# WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A
# PARTICULAR PURPOSE. See the GNU Lesser General Public License for more details.
#
# You should have received a copy of the GNU Lesser General Public License along
# with BigBlueButton; if not, see <http://www.gnu.org/licenses/>.
#

require File.expand_path('../../../lib/recordandplayback', __FILE__)

require 'rubygems'
require 'optimist'
require 'yaml'
require 'json'
require 'set'
require 'erb'
require 'time'

# The format's library: installed as <core>/lib/ai-summary, in the source tree
# as ../lib. config.rb is required as found, so that a symlinked install keeps
# reading the configuration next to it; the rest by real path, which is how
# the library files require each other.
AI_SUMMARY_LIB = %w[../../lib/ai-summary ../lib]
                 .map { |path| File.expand_path(path, File.dirname(File.expand_path(__FILE__))) }
                 .find { |path| File.exist?(File.join(path, 'config.rb')) } ||
                 raise(LoadError, 'ai-summary lib directory not found')
require File.join(AI_SUMMARY_LIB, 'config.rb')
%w[llm_client metrics error_reporting webvtt_parser markdown_converter text_helpers
   extractors templates docs_blocks_builder enablement meeting_metadata].each do |name|
  require File.realpath(File.join(AI_SUMMARY_LIB, "#{name}.rb"))
end

# Parse command line options
opts = Optimist::options do
  opt :meeting_id, "Meeting id to archive", :default => '58f4a6b3-cd07-444d-8564-59116cb53974', :type => String
end

meeting_id = opts[:meeting_id]

props        = BigBlueButton.read_props
format_props = AiSummaryConfig.format_config

include_chat_in_discussion      = format_props.fetch('include_chat_in_discussion', true)
transcript_group_gap_ms         = (format_props.fetch('transcript_group_gap_seconds', 5).to_f * 1000).to_i

# Set up paths
recording_dir = props['recording_dir']
raw_archive_dir = "#{recording_dir}/raw/#{meeting_id}"
log_dir = props['log_dir']
target_dir = "#{recording_dir}/process/ai-summary/#{meeting_id}"
# Left in the process dir when the recording has nothing to summarize; the
# publish step then marks it as published without creating a playback.
NO_CONTENT_MARKER = 'no-content'.freeze
playback_dir = format_props['playback_dir']

# Main processing logic
done_file = "#{recording_dir}/status/processed/#{meeting_id}-ai-summary.done"

# A process dir without a .done status file means a previous run crashed partway
# through. Remove the stale output so this run reprocesses from scratch instead
# of taking the already-processed branch and marking incomplete output as done.
stale_process_dir = FileTest.directory?(target_dir) && !File.exist?(done_file)
FileUtils.rm_rf(target_dir) if stale_process_dir

unless FileTest.directory?(target_dir)
  FileUtils.mkdir_p "#{log_dir}/ai-summary"
  logger = Logger.new("#{log_dir}/ai-summary/process-#{meeting_id}.log", 'daily')
  BigBlueButton.logger = logger
  BigBlueButton.logger.info("Processing script ai-summary.rb")
  # Marks a run boundary in a log that is appended to on every reprocess.
  BigBlueButton.logger.info("AI_SUMMARY_RUN_START v=1 " + ai_summary_logfmt(
    stage: 'process', meeting_id: meeting_id, run_id: ai_summary_run_id
  ))
  process_started_ms = ai_summary_monotonic_ms
  $ai_summary_meeting_id = meeting_id
  LLMClient::Base.reset_call_log
  BigBlueButton.logger.warn("Removed stale process dir from a previous incomplete run: #{target_dir}") if stale_process_dir
  FileUtils.mkdir_p target_dir
  prompt_addition = extract_meta_prompt_addition(raw_archive_dir)
  skip_reason = 'no_content'

  begin
    # Switched off for this meeting: mark it processed with the marker that
    # tells the publish step to create no playback, like a recording with
    # nothing to summarize.
    unless ai_summary_enabled?(BigBlueButton::Events.get_meeting_metadata("#{raw_archive_dir}/events.xml"),
                               format_props, BigBlueButton.logger)
      skip_reason = 'disabled'
      BigBlueButton.logger.info("ai-summary is switched off for #{meeting_id} (#{AI_SUMMARY_ENABLED_META} or " \
                                "enabled_by_default). Marking it as processed without an ai-summary playback.")
      File.write("#{target_dir}/#{NO_CONTENT_MARKER}", "reason=disabled\nai-summary switched off for #{meeting_id}\n")
      File.write(done_file, "Processed #{meeting_id} (ai-summary switched off)")
      exit 0
    end

    # Load events.xml for metadata and extraction
    events_doc = File.open("#{raw_archive_dir}/events.xml") { |f| Nokogiri::XML(f) }

    # Initialize notes extractor and extract content
    notes_extractor = Extractors::NotesExtractor.new
    notes_content = notes_extractor.extract(raw_archive_dir, method(:html_to_plain_text), BigBlueButton.logger)
    notes_plain_text = notes_content&.fetch(:plain_text)
    notes_html_content = notes_content&.fetch(:html)
    # Extract all other data using extractors
    attendees = Extractors::AttendeesExtractor.extract(events_doc, BigBlueButton.logger)

    transcript = Extractors::TranscriptExtractor.extract(raw_archive_dir, target_dir, BigBlueButton.logger, events_doc, format_props)

    Extractors::TranscriptExtractor.diarize_provider_transcriptions(raw_archive_dir, target_dir, BigBlueButton.logger, events_doc)

    # A missing transcript is no longer fatal: the recording may still have
    # shared notes, polls, or chat worth publishing. Degrade gracefully and only
    # bail out later if there is genuinely nothing to show.
    transcript_missing = transcript.nil?
    if transcript_missing
      BigBlueButton.logger.warn("No transcription available for #{meeting_id}. " \
                                "Rendering report without a transcript section.")
    end

    polls = Extractors::PollsExtractor.extract(events_doc, BigBlueButton.logger)
    transcript_gaps = Extractors::TranscriptExtractor.gaps(raw_archive_dir, events_doc, BigBlueButton.logger)

    # Handle transcript format (can be string or hash with plain/diarized)
    transcript_plain    = transcript.is_a?(Hash) ? transcript[:plain]    : transcript
    transcript_diarized = transcript.is_a?(Hash) ? transcript[:diarized] : nil
    transcript_language = transcript.is_a?(Hash) ? transcript[:language] : nil
    transcript_provider = transcript.is_a?(Hash) ? transcript[:provider] : nil

    transcript_cues         = WebVTTParser.parse(transcript_diarized)
    grouped_transcript_cues = group_transcript_cues(transcript_cues, gap_ms: transcript_group_gap_ms)

    # Load locale strings (falls back to English if locale file not found)
    locale_code = resolve_locale_code(format_props, transcript_language, playback_dir)
    locale_file = "#{playback_dir}/locales/#{locale_code}.json"
    locale_file = "#{playback_dir}/locales/en.json" unless File.exist?(locale_file)
    locale_strings = File.exist?(locale_file) ? JSON.parse(File.read(locale_file)) : {}
    BigBlueButton.logger.info("Loaded locale: #{locale_code} from #{locale_file}")

    # Determine recording start time for chat relative timestamps
    recording_start_ms = transcript.is_a?(Hash) ? transcript[:recording_start] : nil
    recording_start_ms ||= Extractors::TranscriptExtractor.extract_recording_start_time(
      events_doc, BigBlueButton.logger
    )

    # Extract public chat messages, filtered to active recording intervals
    recording_intervals = Extractors::EventsExtractor.extract_start_stop_recording_intervals(events_doc)
    chat_messages = if recording_start_ms
      Extractors::ChatExtractor.extract(events_doc, recording_start_ms, BigBlueButton.logger,
                                        recording_intervals: recording_intervals, bbb_props: props)
    else
      BigBlueButton.logger.warn("Skipping chat extraction: could not determine recording_start_ms")
      []
    end

    # Bail out only when there is literally nothing to publish — no transcript,
    # no notes, no polls, and no chat. Otherwise render whatever is available.
    has_any_content = !transcript_missing ||
                      (notes_plain_text && !notes_plain_text.strip.empty?) ||
                      (polls && !polls.empty?) ||
                      !chat_messages.empty?
    #
    # This is not a failure: the recording simply has nothing to summarize (e.g.
    # only the screen was shared). Exiting non-zero would leave a .fail status, and
    # BigBlueButton's daily cleanup keeps the raw files of any recording that has
    # a failed format, so they would never be removed. Mark the recording as
    # processed instead, with a marker that tells the publish step to publish no
    # playback for it.
    unless has_any_content
      BigBlueButton.logger.info("Nothing to publish for #{meeting_id}: no transcript, notes, polls, or chat. " \
                                "Marking it as processed without an ai-summary playback.")
      File.write("#{target_dir}/#{NO_CONTENT_MARKER}", "reason=no_content\nNo transcript, notes, polls, or chat for #{meeting_id}\n")
      File.write(done_file, "Processed #{meeting_id} (nothing to publish)")
      exit 0
    end

    meeting_metadata = BigBlueButton::Events.get_meeting_metadata("#{raw_archive_dir}/events.xml")

    # llm.summary_mode: 'structured' (default) asks for the summary and the
    # action items as one JSON object; 'text' keeps the earlier free-text
    # summary plus a separate action-items call.
    summary_mode = (format_props['llm'] || {})['summary_mode'].to_s.strip
    summary_mode = 'structured' if summary_mode.empty?
    structured = nil
    if summary_mode == 'structured'
      structured = Extractors::StructuredSummaryExtractor.extract(
        target_dir, BigBlueButton.logger,
        meeting_name: meeting_metadata['meetingName'].to_s,
        transcript_lines: Extractors::PromptSections.transcript_lines(transcript_cues),
        notes: notes_plain_text, polls: polls, chat: chat_messages, gaps: transcript_gaps,
        language: transcript_language, prompt_addition: prompt_addition, strings: locale_strings
      )
    end

    if structured.is_a?(Hash)
      summary      = structured[:markdown]
      action_items = structured[:action_items]
    elsif structured.nil? && summary_mode == 'structured'
      # LLM disabled, or the call failed (already logged): no summary.
      summary      = nil
      action_items = []
    else
      if structured == :unparsable
        BigBlueButton.logger.warn('Falling back to the plain-text summary and a separate action-items call')
      end
      summary = Extractors::SummaryExtractor.extract(
        notes_plain_text, transcript_plain, target_dir, BigBlueButton.logger,
        polls: polls, language: transcript_language, chat: chat_messages, prompt_addition: prompt_addition
      )

      # Extract action items using LLM
      action_items = Extractors::ActionItemsExtractor.extract(
        summary, transcript_plain, target_dir, BigBlueButton.logger,
        polls: polls, language: transcript_language, chat: chat_messages, prompt_addition: prompt_addition
      )
    end

    # One line per stretch of speech that could not be transcribed, for the
    # notice in every output.
    transcript_gap_lines = transcript_gaps.map do |g|
      fmt = ->(ms) { Extractors::PromptSections.hhmmss(ms) }
      locale_strings.fetch('transcript_gap_item', '{speaker} ({from} to {to})')
                    .gsub('{speaker}', g[:speaker] || locale_strings.fetch('transcript_gap_everyone', 'all participants'))
                    .gsub('{from}', fmt.(g[:from_ms]))
                    .gsub('{to}', g[:to_ms] ? fmt.(g[:to_ms]) : locale_strings.fetch('transcript_gap_end', 'the end'))
    end

    # Build merged discussion timeline for markdown (grouped cues + chat messages) sorted by time
    discussion_timeline = []
    unless grouped_transcript_cues.empty?
      discussion_timeline = grouped_transcript_cues.map do |cue|
        { type: :transcript, timestamp_ms: vtt_timestamp_to_ms(cue[:start]),
          display_time: cue[:start], start: cue[:start], end: cue[:end],
          speaker: cue[:speaker], text: cue[:text] }
      end
      if include_chat_in_discussion
        chat_messages.each do |msg|
          ms = [msg[:timestamp_ms], 0].max
          total_s = ms / 1000
          h = total_s / 3600; m = (total_s % 3600) / 60; s = total_s % 60
          discussion_timeline << { type: :chat, timestamp_ms: msg[:timestamp_ms],
                                   display_time: format('%02d:%02d:%02d.%03d', h, m, s, ms % 1000),
                                   sender: msg[:sender],
                                   # Markdown passes HTML through, so text a participant
                                   # typed must not reach the document as markup.
                                   message: msg[:message].gsub('&', '&amp;').gsub('<', '&lt;').gsub('>', '&gt;') }
        end
      end
      discussion_timeline.sort_by! { |item| item[:timestamp_ms] }
      BigBlueButton.logger.info(
        "Built discussion timeline: #{discussion_timeline.size} items " \
        "(#{grouped_transcript_cues.size} grouped transcript cues + #{chat_messages.size} chat messages)"
      )
    end

    # Collect all data for markdown template
    md_template_data = {
      notes_content: notes_plain_text,
      attendees: attendees,
      transcript: transcript_plain,
      transcript_diarized: grouped_transcript_cues,
      polls: polls,
      summary: summary,
      action_items: action_items,
      discussion_timeline: discussion_timeline,
      transcript_gaps: transcript_gap_lines,
      strings: locale_strings
    }

    # Render markdown from ERB template
    BigBlueButton.logger.info("Rendering ai-summary.md from template")
    template_path = "#{playback_dir}/ai-summary.md.erb"
    notes_md_content = render_markdown_into_template(template_path, md_template_data)
    File.write("#{target_dir}/ai-summary.md", notes_md_content)
    BigBlueButton.logger.info("Created ai-summary.md with #{attendees.length} attendees")

    # Generate HTML report
    BigBlueButton.logger.info("Rendering ai-summary.html from template")

    # Convert summary markdown to HTML for structured rendering
    summary_html = summary && !summary.empty? ? MarkdownConverter.convert(summary) : nil

    # Meeting name and date from events.xml metadata
    meeting_name = meeting_metadata['meetingName'].to_s
    meeting_name = locale_strings.fetch("meeting_title_fallback", "BigBlueButton Session") if meeting_name.empty?

    # Get meeting date from MeetingConfigurationEvent
    meeting_date_str = events_doc.at_xpath("//event[@eventname='MeetingConfigurationEvent']/date")&.text
    meeting_date = begin
      format_localized_date(Time.parse(meeting_date_str), locale_strings) if meeting_date_str
    rescue
      nil
    end

    # Build subtitle from date, duration, and attendees
    subtitle_parts = []
    subtitle_parts << meeting_date if meeting_date
    duration_ms = BigBlueButton::Events.get_recording_length(events_doc)
    if duration_ms > 0
      duration_min = (duration_ms / 60000.0).round
      duration_label = duration_min == 1 ? locale_strings.fetch("duration_minute", "minute") : locale_strings.fetch("duration_minutes", "minutes")
      subtitle_parts << "#{duration_min} #{duration_label}"
    end
    subtitle_parts << attendees.join(', ') if attendees.any?
    subtitle = subtitle_parts.join(' — ')
    subtitle = locale_strings.fetch("subtitle_fallback", "Meeting notes, transcript, and AI-generated summary") if subtitle.empty?

    # Prepare HTML template data
    html_data = {
      title: meeting_name,
      subtitle: subtitle,
      attendees: attendees,
      attendee_count: attendees.length,
      transcript_format: locale_strings.fetch("transcript_format_labeled", "Speaker-labeled"),
      shared_notes: notes_html_content,
      notes_plain_text: notes_plain_text,
      polls: polls,
      summary: summary,
      summary_html: summary_html,
      action_items: action_items,
      has_transcript: !transcript_cues.empty?,
      has_chat: !chat_messages.empty?,
      transcript_missing: transcript_missing,
      transcript_gaps: transcript_gap_lines,
      include_chat: include_chat_in_discussion,
      transcript_provider: transcript_provider,
      transcript_cues_json: transcript_cues.map { |c|
        { start_ms: vtt_timestamp_to_ms(c[:start]), end_ms: vtt_timestamp_to_ms(c[:end]),
          speaker: c[:speaker], text: c[:text] }
      }.to_json.gsub('</', '<\/'),
      chat_messages_json: chat_messages.map { |m|
        { timestamp_ms: m[:timestamp_ms], sender: m[:sender], message: m[:message] }
      }.to_json.gsub('</', '<\/'),
      group_gap_ms: transcript_group_gap_ms,
      footer: "#{locale_strings.fetch('footer_prefix', 'Generated by BigBlueButton:')} #{format_localized_date(Time.now, locale_strings)}",
      strings: locale_strings
    }

    # Render HTML
    html_template_path = "#{playback_dir}/ai-summary.html.erb"
    html_content = render_html_template(html_template_path, html_data)
    File.write("#{target_dir}/ai-summary.html", html_content)
    BigBlueButton.logger.info("Created ai-summary.html with #{attendees.length} attendees and #{transcript_cues.length} transcript cues")

    # Render BlockNote-compatible JSON document - Should look like the generated markdown
    BigBlueButton.logger.info("Building ai-summary.json")
    json_content = JSON.pretty_generate(DocsBlocksBuilder.new(md_template_data).blocks)
    File.write("#{target_dir}/ai-summary.json", "#{json_content}\n")
    BigBlueButton.logger.info("Created ai-summary.json")

    metadata = build_metadata_xml(meeting_id, events_doc, raw_archive_dir)

    # Write metadata.xml
    File.write("#{target_dir}/metadata.xml", metadata.root)
    BigBlueButton.logger.info("Created metadata.xml with state=processed and timing info")

    # Timings for this stage. The publish stage reads this file (before it
    # deletes the process dir) to build the whole-pipeline rollup.
    process_ms = ai_summary_monotonic_ms - process_started_ms
    llm_calls = LLMClient::Base.call_log
    llm_timings = {
      'llm_calls'           => llm_calls.length,
      # Fall back to the configured provider for runs that make no calls at all —
      # a client that raised in its constructor, or nothing to summarise — so
      # publish can still name the provider.
      'llm_provider'        => (llm_calls.first && llm_calls.first[:provider]) || LLMClient::Base.configured_provider,
      'llm_model'           => llm_calls.first && llm_calls.first[:model],
      'llm_summary_ms'      => llm_calls.select { |c| c[:op] == 'summary' }.sum { |c| c[:ms] },
      'llm_action_items_ms' => llm_calls.select { |c| c[:op] == 'action_items' }.sum { |c| c[:ms] },
      'llm_total_ms'        => llm_calls.sum { |c| c[:ms] },
      'llm_failed_calls'    => llm_calls.count { |c| !c[:ok] },
      'summary_notes_lost'  => $ai_summary_notes_lost.to_i
    }
    summary_present = File.exist?("#{target_dir}/summary.txt")
    # 'ok' means this stage produced what it exists to produce, matching the
    # transcription stage. A failed LLM call still publishes the recording, so
    # it is 'degraded', not 'failed' — 'failed' is reserved for the rescue below.
    #
    # Failed calls alone are not enough: a missing API key or an unknown provider
    # raises in the client constructor, before anything reaches Base#timed, so a
    # server with no key at all records zero calls and would look clean. Hence
    # the summary_present arm — with 'disabled' exempted, the one provider that
    # is meant to produce nothing.
    llm_disabled = llm_timings['llm_provider'].to_s == 'disabled'
    # So is a long meeting whose notes had to give up decisions or action items
    # to fit the model's context (see StructuredSummaryExtractor.shrink_note).
    process_outcome = if llm_timings['llm_failed_calls'].to_i.positive? ||
                         llm_timings['summary_notes_lost'].to_i.positive? ||
                         (!summary_present && !llm_disabled)
                        'degraded'
                      else
                        'ok'
                      end
    process_timings = llm_timings.merge(
      'schema' => 1, 'stage' => 'process', 'run_id' => ai_summary_run_id,
      'meeting_id' => meeting_id, 'script_ms' => process_ms,
      'summary_present' => summary_present,
      'outcome' => process_outcome
    )
    File.write("#{target_dir}/ai-summary-timings.json", JSON.pretty_generate(process_timings))

    emit_ai_summary_metrics(BigBlueButton.logger,
                            stage: 'process', meeting_id: meeting_id, run_id: ai_summary_run_id,
                            outcome: process_outcome, script_ms: process_ms,
                            llm_provider: llm_timings['llm_provider'], llm_model: llm_timings['llm_model'],
                            llm_calls: llm_timings['llm_calls'],
                            llm_summary_ms: llm_timings['llm_summary_ms'],
                            llm_action_items_ms: llm_timings['llm_action_items_ms'],
                            llm_total_ms: llm_timings['llm_total_ms'],
                            llm_failed_calls: llm_timings['llm_failed_calls'],
                            summary_notes_lost: llm_timings['summary_notes_lost'],
                            summary_present: summary_present,
                            action_items: (JSON.parse(File.read("#{target_dir}/action_items.json")).length rescue nil))

    # Write status file
    File.write(done_file, "Processed #{meeting_id}")

  rescue SystemExit => e
    # A deliberate exit (the "switched off" and "nothing to publish" bail-outs
    # above are the only ones in this block) is not a crash, and `rescue Exception` below would report it
    # as error_class=SystemExit with a backtrace. Still emit a line: a run with no
    # metrics line at all is indistinguishable from the process being killed.
    emit_ai_summary_metrics(BigBlueButton.logger,
                            stage: 'process', meeting_id: meeting_id, run_id: ai_summary_run_id,
                            outcome: e.success? ? 'skipped' : 'failed', reason: skip_reason,
                            script_ms: ai_summary_monotonic_ms - process_started_ms)
    raise
  rescue Exception => e
    BigBlueButton.logger.error(e.message)
    e.backtrace.each do |traceline|
      BigBlueButton.logger.error(traceline)
    end
    # A failed run's durations are the interesting ones — emit before exiting.
    emit_ai_summary_metrics(BigBlueButton.logger,
                            stage: 'process', meeting_id: meeting_id, run_id: ai_summary_run_id,
                            outcome: 'failed', error_class: e.class.name,
                            script_ms: ai_summary_monotonic_ms - process_started_ms,
                            llm_total_ms: LLMClient::Base.call_log.sum { |c| c[:ms] })
    exit 1
  end
else
  File.write(done_file, "Processed #{meeting_id}")
end
