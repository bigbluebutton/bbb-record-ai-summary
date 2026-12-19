# frozen_string_literal: false

# Text-mode meeting summary from the LLM.

require_relative '../llm_client'
require_relative '../error_reporting'

module Extractors
  class SummaryExtractor
    # Room taken by the text-mode system prompt (configurable, so estimated).
    PROMPT_CHARS_ESTIMATE = 4_000

    def self.polls_to_text(polls)
      return nil if polls.nil? || polls.empty?

      lines = polls.each_with_index.map do |poll, i|
        answers = poll[:answers].map { |a| "  - #{a[:text]}: #{a[:votes]} vote(s)" }.join("\n")
        "Poll #{i + 1}: #{poll[:question]}\n#{answers}"
      end
      lines.join("\n\n")
    end

    def self.format_chat_timestamp(ms)
      ms = [ms, 0].max
      total_seconds = ms / 1000
      hours   = total_seconds / 3600
      minutes = (total_seconds % 3600) / 60
      seconds = total_seconds % 60
      hours > 0 ? format('%d:%02d:%02d', hours, minutes, seconds) : format('%d:%02d', minutes, seconds)
    end

    # Summarize input larger than +budget+ characters by splitting it into windows,
    # summarizing each (map), then summarizing the window summaries (reduce). Each
    # call goes through the client's normal summary system prompt, so the output
    # language/style stays consistent.
    def self.map_reduce_summarize(client, text, logger, budget)
      windows = chunk_text(text, budget)
      logger.info("Input is #{text.length} chars (> #{budget}) — map-reduce over #{windows.size} window(s)")

      partials = windows.each_with_index.filter_map do |window, i|
        piece = client.summarize(
          "This is part #{i + 1} of #{windows.size} of a longer meeting. " \
          "Summarize just this part:\n\n#{window}"
        )
        piece&.strip unless piece.nil? || piece.strip.empty?
      end

      return nil if partials.empty?
      return partials.first if partials.size == 1

      combined = partials.each_with_index.map { |p, i| "PART #{i + 1} SUMMARY:\n#{p}" }.join("\n\n")
      logger.info("Reducing #{partials.size} partial summaries into a final summary")
      final = client.summarize(
        "The following are summaries of consecutive parts of one meeting. " \
        "Write a single cohesive summary of the whole meeting:\n\n#{combined}"
      )
      final && !final.strip.empty? ? final.strip : combined
    end

    # Split text into windows of at most +size+ characters, preferring paragraph
    # boundaries; a single paragraph longer than +size+ is hard-split.
    def self.chunk_text(text, size)
      windows = []
      current = +''
      text.split(/\n\n+/).each do |para|
        if current.empty?
          current = para.dup
        elsif current.length + 2 + para.length <= size
          current << "\n\n" << para
        else
          windows << current
          current = para.dup
        end

        while current.length > size
          windows << current[0, size]
          current = current[size..] || +''
        end
      end
      windows << current unless current.empty?
      windows
    end

    def self.extract(notes_content, transcript, target_dir, logger, polls: nil, language: nil, chat: nil, prompt_addition: nil)
      # Build structured prompt with clear section labels
      sections = []
      sections << "SHARED NOTES:\n#{notes_content}" if notes_content && !notes_content.empty?
      sections << "AUDIO TRANSCRIPT:\n#{transcript}" if transcript && !transcript.empty?
      polls_text = polls_to_text(polls)
      sections << "POLL RESULTS:\n#{polls_text}" if polls_text
      if chat && !chat.empty?
        chat_lines = chat.map { |m| "[#{format_chat_timestamp(m[:timestamp_ms])}] #{m[:sender]}: #{m[:message]}" }
        sections << "CHAT MESSAGES:\n#{chat_lines.join("\n")}"
      end
      combined_text = sections.join("\n\n")

      return nil if combined_text.empty?

      logger.info("Preparing to generate summary for #{combined_text.length} characters")

      # Create LLM client
      begin
        llm_client = LLMClient::Base.create(logger, language: language, prompt_addition: prompt_addition)
      rescue StandardError => e
        # Re-raise the original error rather than wrapping it in a RuntimeError:
        # the class is what tells an operator whether this is a bad config, the
        # provider, or us.
        logger.error("Failed to initialize LLM client: #{e.class}: #{e.message}")
        raise
      end

      # Generate summary (map-reduce when the input is too large for one call)
      logger.info("Generating summary using LLM...")
      budget = llm_client.input_char_budget(PROMPT_CHARS_ESTIMATE,
                                            chars_per_token: LLMClient::Base.chars_per_token(combined_text))
      summary = if combined_text.length <= budget
                  llm_client.summarize(combined_text)
                else
                  map_reduce_summarize(llm_client, combined_text, logger, budget)
                end

      # Return nil if disabled or empty response
      logger.warn("LLM returned nil or empty summary — skipping summary section") if summary.nil? || summary.strip.empty?
      return nil if summary.nil? || summary.strip.empty?

      # Save summary to file
      summary_file = "#{target_dir}/summary.txt"
      File.write(summary_file, summary.strip)

      logger.info("Generated summary: #{summary.length} characters, saved to summary.txt")
      summary.strip
    rescue StandardError => e
      emit_ai_summary_error(logger, stage: 'process', phase: 'llm_summary',
                            meeting_id: $ai_summary_meeting_id, error: e)
      logger.error("Summary generation failed: #{e.message}")
      nil
    end
  end
end
