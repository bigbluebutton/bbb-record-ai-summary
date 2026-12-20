# frozen_string_literal: false

# Reads transcription.json and writes the speaker-labeled transcript (WebVTT,
# JSON, plain text). The caller loads the BigBlueButton recording library.

require 'json'
require_relative 'events'

module Extractors
  # Reads pre-computed transcription from post_archive/transcribe_audio.rb output
  # Expected input: raw_archive_dir/transcription/transcription.json
  class TranscriptExtractor
    # Maximum characters in a single VTT cue text before splitting at sentence boundaries
    MAX_CUE_CHARS = 200
    # Maximum duration (ms) for a single VTT cue before splitting
    MAX_CUE_DURATION_MS = 15_000

    # Extract transcript from pre-computed transcription.json.
    # Returns { plain: String, diarized: String } or nil if no transcription found.
    def self.extract(raw_archive_dir, target_dir, logger, events_doc = nil, config = {})
      transcription_file = "#{raw_archive_dir}/transcription/transcription.json"

      unless File.exist?(transcription_file)
        logger.warn("No transcription.json found at #{transcription_file}. " \
                    "Run post_archive/transcribe_audio.rb first.")
        return nil
      end

      begin
        json_data = JSON.parse(File.read(transcription_file))
      rescue JSON::ParserError => e
        logger.error("Failed to parse transcription.json: #{e.message}")
        return nil
      end

      provider = json_data['provider']
      logger.info("Using transcription from provider: #{provider}") if provider

      tracks_data = json_data['tracks'] || []

      if tracks_data.empty?
        logger.warn("No tracks in transcription.json")
        return nil
      end

      # Determine recording start time, intervals, and audio track → speaker mappings from events.xml
      recording_start      = nil
      audio_tracks         = {}
      livekit              = false
      recording_intervals  = []

      if events_doc
        recording_start     = extract_recording_start_time(events_doc, logger)
        audio_tracks        = extract_audio_track_mappings(events_doc, logger)
        livekit             = events_doc.xpath("//event[@eventname='AudioTrackPublishedEvent']").any?
        recording_intervals = EventsExtractor.extract_start_stop_recording_intervals(events_doc)
      end

      unless recording_start
        logger.error("Could not determine recording start time from events.xml")
        return nil
      end

      segments = build_segments_from_tracks(tracks_data, audio_tracks,
                                            events_doc, livekit, recording_intervals, logger)

      if segments.empty?
        logger.warn("No transcript segments found in transcription.json")
        return nil
      end

      segments.sort_by! { |s| s[:abs_start] }
      logger.info("Loaded #{segments.size} segments from transcription.json " \
                  "(#{tracks_data.size} track(s))")

      # Generate speaker-attributed cues, then serialize to VTT and JSON
      transcription_cues = create_transcription_cues(segments, logger)
      
      # Generate WebVTT
      diarized_vtt       = format_cues_into_vtt(transcription_cues)
      diarized_file      = "#{target_dir}/transcript_diarized.vtt"
      File.write(diarized_file, diarized_vtt)
      logger.info("Saved diarized transcript: #{diarized_file}")

      # Generate JSON
      diarized_json = format_cues_into_json(transcription_cues)
      diarized_json_file = "#{target_dir}/transcript_diarized.json"
      File.write(diarized_json_file, JSON.pretty_generate(diarized_json))
      logger.info("Saved diarized JSON transcript: #{diarized_json_file}")

      # Generate plain text
      plain_text      = generate_plain_text(segments)
      transcript_file = "#{target_dir}/transcript.txt"
      File.write(transcript_file, plain_text)
      logger.info("Saved plain transcript: #{transcript_file}")

      { plain: plain_text, diarized: diarized_vtt, language: json_data['language'], recording_start: recording_start, provider: provider }
    end

    # Stretches of the recording where a speaker's speech is missing because
    # their track failed to transcribe (marked "failed" by the transcription
    # stage). Returns [{ speaker:, from_ms:, to_ms: }] in playback time;
    # speaker is nil for a track that holds everyone (FreeSWITCH), to_ms is
    # nil when the track's length is unknown.
    def self.gaps(raw_archive_dir, events_doc, logger)
      file = "#{raw_archive_dir}/transcription/transcription.json"
      return [] unless File.exist?(file)

      failed = (JSON.parse(File.read(file))['tracks'] || []).select { |t| t['failed'] }
      return [] if failed.empty?

      audio_tracks        = extract_audio_track_mappings(events_doc, logger)
      livekit             = events_doc.xpath("//event[@eventname='AudioTrackPublishedEvent']").any?
      recording_intervals = EventsExtractor.extract_start_stop_recording_intervals(events_doc)
      gaps = failed.map do |track|
        from = calculate_section_offset(events_doc, track['file'], livekit: livekit,
                                        recording_intervals: recording_intervals)
        to = track['duration_ms'] ? from + track['duration_ms'].to_i : nil
        { speaker: livekit ? audio_tracks.dig(track['file'], :name) : nil,
          from_ms: [from, 0].max, to_ms: to && [to, 0].max }
      end
      logger.warn("#{gaps.size} audio track(s) failed to transcribe: their speech is missing from the transcript")
      gaps.sort_by { |g| g[:from_ms] }
    rescue JSON::ParserError
      []
    end

    def self.diarize_provider_transcriptions(raw_archive_dir, target_dir, logger, events_doc)
      recording_start     = extract_recording_start_time(events_doc, logger)
      return [] unless recording_start

      audio_tracks        = extract_audio_track_mappings(events_doc, logger)
      livekit             = events_doc.xpath("//event[@eventname='AudioTrackPublishedEvent']").any?
      recording_intervals = EventsExtractor.extract_start_stop_recording_intervals(events_doc)
      provider_files      = Dir.glob("#{raw_archive_dir}/transcription/transcription_*.json").sort
      return [] if provider_files.empty?

      provider_files.filter_map do |src|
        provider_name = File.basename(src, '.json').delete_prefix('transcription_')
        begin
          json_data = JSON.parse(File.read(src))
        rescue JSON::ParserError => e
          logger.error("Failed to parse #{File.basename(src)}: #{e.message}")
          next
        end

        segments = build_segments_from_tracks(json_data['tracks'] || [], audio_tracks,
                                              events_doc, livekit, recording_intervals, logger)
        if segments.empty?
          logger.warn("No segments in #{File.basename(src)}, skipping diarization")
          next
        end

        segments.sort_by! { |s| s[:abs_start] }
        cues          = create_transcription_cues(segments, logger)
        diarized_json = format_cues_into_json(cues)
        out_file      = "#{target_dir}/transcript_diarized_#{provider_name}.json"
        File.write(out_file, JSON.pretty_generate(diarized_json))
        logger.info("Saved diarized transcript for provider '#{provider_name}': #{out_file}")
        provider_name
      end
    end

    private

    def self.build_segments_from_tracks(tracks_data, audio_tracks, events_doc, livekit, recording_intervals, logger)
      segments = []
      tracks_data.each do |track|
        file_basename  = track['file']
        track_info     = audio_tracks[file_basename]

        unless track_info
          logger.warn("No speaker mapping for audio track '#{file_basename}', " \
                      "attributing to 'Unknown Speaker'")
          track_info = { user_id: file_basename, name: 'Unknown Speaker' }
        end

        section_offset = calculate_section_offset(events_doc, file_basename,
                                                  livekit: livekit,
                                                  recording_intervals: recording_intervals)

        (track['segments'] || []).each do |seg|
          text = seg['text'].to_s.strip
          next if text.empty?

          # FreeSWITCH: per-segment speaker_id or speaker_ids carries the userId(s).
          if (ids = seg['speaker_ids'])&.any?
            speaker_names = ids.filter_map { |uid| audio_tracks.dig(uid, :name) }
            speaker_names = [track_info[:name]] if speaker_names.empty?
            user_id = ids.join('|')
            name    = speaker_names.join(' | ')
          elsif (sp = seg['speaker_id'] && audio_tracks[seg['speaker_id']])
            user_id = sp[:user_id]
            name    = sp[:name]
          else
            user_id = track_info[:user_id]
            name    = track_info[:name]
          end

          segments << {
            abs_start: section_offset + seg.dig('offsets', 'from').to_i,
            abs_end:   section_offset + seg.dig('offsets', 'to').to_i,
            user_id:   user_id,
            name:      name,
            text:      text
          }
        end
      end
      segments
    end

    # Format milliseconds as "HH:MM:SS.mmm"
    def self.format_timestamp(ms)
      ms           = [ms, 0].max
      total_seconds = ms / 1000
      millis        = ms % 1000
      hours         = total_seconds / 3600
      minutes       = (total_seconds % 3600) / 60
      seconds       = total_seconds % 60
      format('%02d:%02d:%02d.%03d', hours, minutes, seconds, millis)
    end

    # Build speaker-attributed cues from a sorted segment list.
    #
    # Cues are cut at real segment boundaries, so every cue's start/end come from
    # actual transcription timestamps rather than char-ratio interpolation. A cue
    # is flushed when the speaker changes, or when appending the next segment
    # would push it past MAX_CUE_CHARS or MAX_CUE_DURATION_MS.
    # Returns: [{start_ms:, end_ms:, speaker:, text:}]
    def self.create_transcription_cues(segments, logger)
      return [] if segments.empty?

      cues  = []
      group = []   # segments accumulated for the current cue

      flush = lambda do
        emit_cue_from_group(cues, group)
        group = []
      end

      segments.each do |seg|
        if group.any?
          speaker_changed = group.last[:user_id] != seg[:user_id]
          # +group.size accounts for the spaces join() inserts between segments.
          joined_len      = group.sum { |s| s[:text].length } + group.size + seg[:text].length
          duration        = seg[:abs_end] - group.first[:abs_start]
          flush.call if speaker_changed || joined_len >= MAX_CUE_CHARS || duration > MAX_CUE_DURATION_MS
        end
        group << seg
      end
      flush.call

      cues.sort_by! { |c| c[:start_ms] }
      logger.info("Generated #{cues.size} transcript cues")
      cues
    end

    # Emit one cue for a run of same-speaker segments using their real
    # timestamps. Only a lone segment whose own text exceeds MAX_CUE_CHARS is
    # sub-split by sentence (interpolated), because there are no inner segment
    # boundaries to cut on — the case Albert's one-segment-per-chunk output hits.
    def self.emit_cue_from_group(cues, group)
      return if group.empty?

      text = group.map { |s| s[:text] }.join(' ').strip
      return if text.empty?

      if group.size == 1 && text.length > MAX_CUE_CHARS
        collect_cues(cues, group.first[:name], text, group.first[:abs_start], group.first[:abs_end])
      else
        cues << { start_ms: group.first[:abs_start],
                  end_ms:   group.last[:abs_end],
                  speaker:  group.first[:name],
                  text:     text }
      end
    end

    def self.format_cues_into_json(transcription_cues)
      transcription_cues.map do |cue|
        { from: format_timestamp(cue[:start_ms]), to: format_timestamp(cue[:end_ms]),
          user_name: cue[:speaker], text: cue[:text] }
      end
    end

    # Format cues array as a WebVTT string
    def self.format_cues_into_vtt(transcription_cues)
      lines = ['WEBVTT', '']
      transcription_cues.each do |cue|
        lines << "#{format_timestamp(cue[:start_ms])} --> #{format_timestamp(cue[:end_ms])}"
        lines << "#{cue[:speaker]}: #{cue[:text]}"
        lines << ''
      end
      lines.join("\n")
    end

    # Collect one or more VTT cues into the array, splitting long text at sentence boundaries.
    # abs_start/abs_end are already effective recording ms (pause time excluded).
    def self.collect_cues(cues, speaker_name, full_text, abs_start, abs_end)
      text = full_text.strip
      return if text.empty?

      if text.length <= MAX_CUE_CHARS
        cues << { start_ms: abs_start,
                  end_ms:   abs_end,
                  speaker:  speaker_name,
                  text:     text }
        return
      end

      sentences      = split_into_sentences(text)
      total_duration = abs_end - abs_start
      total_chars    = text.length

      current_group        = []
      current_group_chars  = 0
      group_start_chars    = 0

      sentences.each_with_index do |sentence, idx|
        current_group       << sentence
        current_group_chars += sentence.length
        at_end               = idx == sentences.length - 1
        group_text           = current_group.join(' ')

        next unless group_text.length >= MAX_CUE_CHARS / 2 || at_end

        char_ratio_start = total_chars > 0 ? group_start_chars.to_f / total_chars : 0
        char_ratio_end   = total_chars > 0 ? (group_start_chars + current_group_chars).to_f / total_chars : 1

        cue_abs_start = abs_start + (total_duration * char_ratio_start).to_i
        cue_abs_end   = abs_start + (total_duration * char_ratio_end).to_i

        cues << { start_ms: cue_abs_start,
                  end_ms:   cue_abs_end,
                  speaker:  speaker_name,
                  text:     group_text.strip }

        group_start_chars  += current_group_chars
        current_group        = []
        current_group_chars  = 0
      end
    end

    # Split text into sentences at .!? boundaries
    def self.split_into_sentences(text)
      sentences = text.scan(/[^.!?]*[.!?]+(?:\s|$)|[^.!?]+$/).map(&:strip).reject(&:empty?)
      sentences.empty? ? [text] : sentences
    end

    # Generate plain text transcript with speaker-grouped lines
    def self.generate_plain_text(segments)
      return '' if segments.empty?

      lines              = []
      current_speaker_id = nil

      segments.each do |seg|
        if seg[:user_id] != current_speaker_id
          current_speaker_id = seg[:user_id]
          lines << '' unless lines.empty?
          lines << "#{seg[:name]}:"
        end
        lines << seg[:text]
      end

      lines.join("\n")
    end

    # Recording start on the events' monotonic clock: the `timestamp` attribute
    # (milliseconds since the server started) of the first RecordStatusEvent that
    # turns recording on, else of the first event. Every offset is a difference
    # between two `timestamp` attributes; the timestampUTC child is wall-clock
    # time, which jumps when the server's clock is corrected.
    def self.extract_recording_start_time(events_doc, logger)
      record_event = events_doc.xpath("//event[@eventname='RecordStatusEvent']").find do |e|
        e.xpath('status').text.strip == 'true'
      end

      ts = record_event && record_event['timestamp'].to_i
      if ts && ts > 0
        logger.info("Recording start from RecordStatusEvent timestamp: #{ts}")
        return ts
      end

      ts = BigBlueButton::Events.first_event_timestamp(events_doc)
      if ts && ts > 0
        logger.info("Recording start from first event timestamp: #{ts}")
        return ts
      end

      logger.warn("Could not determine recording start from the event timestamps in events.xml")
      nil
    end

    # Build hash: audio_file_basename => { user_id:, name: }
    def self.extract_audio_track_mappings(events_doc, logger)
      user_names = {}
      events_doc.xpath("//event[@eventname='ParticipantJoinEvent']").each do |event|
        user_id = event.xpath('userId').text.strip
        name    = event.xpath('name').text.strip
        user_names[user_id] = name unless user_id.empty? || name.empty?
      end
      logger.info("Found #{user_names.size} participant(s) in events.xml")

      audio_tracks = {}
      events_doc.xpath("//event[@eventname='AudioTrackPublishedEvent']").each do |event|
        user_id  = event.xpath('userId').text.strip
        filename = event.xpath('filename').text.strip

        next if user_id.empty? || filename.empty?

        basename = File.basename(filename)
        audio_tracks[basename] = {
          user_id: user_id,
          name:    user_names[user_id] || "Unknown (#{user_id})"
        }
      end
      logger.info("Found #{audio_tracks.size} AudioTrackPublishedEvent(s)")

      # Also add userId-keyed entries so that FreeSWITCH segments carrying speaker_id
      # can be resolved by build_segments_from_tracks without a separate lookup map.
      user_names.each do |uid, name|
        audio_tracks[uid] ||= { user_id: uid, name: name }
      end

      audio_tracks
    end

    # Returns the effective playback position (ms, pause-excluded) at which
    # the given audio file starts. Adding this to the transcription segment's
    def self.calculate_section_offset(events_doc, filename, livekit:, recording_intervals:)
      return 0 if recording_intervals.empty?

      audio_basename = File.basename(filename.to_s)

      event_name = livekit ? 'AudioTrackPublishedEvent' : 'StartRecordingEvent'
      ev = events_doc.xpath("//event[@eventname='#{event_name}']").find do |e|
        File.basename(e.at_xpath('filename')&.text.to_s) == audio_basename
      end
      section_start = ev&.[]('timestamp')&.to_i

      return 0 unless section_start && section_start > 0

      first_start = recording_intervals.first[0]

      # Section started before recording began (e.g. participant joined early).
      # Return a negative offset so whisper timestamps shift left to align
      # with playback position 0.
      return section_start - first_start if section_start < first_start

      # Sum recording time that elapsed before this section started.
      offset = 0
      recording_intervals.each do |start_ts, stop_ts|
        break if start_ts >= section_start
        effective_end = stop_ts ? [stop_ts, section_start].min : section_start
        offset += effective_end - start_ts
      end
      offset
    end
  end
end
