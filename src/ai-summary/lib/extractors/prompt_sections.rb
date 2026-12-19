# frozen_string_literal: false

# Helpers that put each piece of meeting data in its own fenced section of
# the LLM input.

require 'json'
require_relative '../llm_client'
require_relative '../text_helpers'
require_relative 'summary'

module Extractors
  # Shared helpers for building LLM input: every piece of meeting data goes in
  # its own fenced section, so the model can tell data from instructions.
  module PromptSections
    # Formats a playback position (ms) as hh:mm:ss, the form the model is asked
    # to copy back as a time reference.
    def self.hhmmss(ms)
      total = [ms.to_i, 0].max / 1000
      format('%02d:%02d:%02d', total / 3600, (total % 3600) / 60, total % 60)
    end

    # Participants write the chat, the notes and (through speech) the
    # transcript. A fence marker inside that text could close its section early
    # and smuggle in text that reads as an instruction, so markers are broken up.
    def self.sanitize(text)
      text.to_s.gsub(/<<<\s*(BEGIN|END)/i, '<< <\1')
    end

    def self.fence(name, body)
      "<<<BEGIN #{name}>>>\n#{sanitize(body).strip}\n<<<END #{name}>>>"
    end

    # One line per speaker turn: "[hh:mm:ss] Name: text". Consecutive cues of
    # the same speaker close together are merged so the model sees turns rather
    # than subtitle-sized fragments.
    def self.transcript_lines(cues, gap_ms: 10_000)
      group_transcript_cues(cues, gap_ms: gap_ms).map do |cue|
        "[#{hhmmss(vtt_timestamp_to_ms(cue[:start]))}] #{cue[:speaker]}: #{cue[:text]}"
      end
    end

    def self.chat_lines(chat)
      (chat || []).map { |m| "[#{hhmmss(m[:timestamp_ms])}] #{m[:sender]}: #{m[:message]}" }
    end

    def self.polls_text(polls)
      SummaryExtractor.polls_to_text(polls)
    end
  end
end
