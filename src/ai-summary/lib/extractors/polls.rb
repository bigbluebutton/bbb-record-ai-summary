# frozen_string_literal: false

# Published polls, and polls that were started but never published.

require 'json'
require 'set'

module Extractors
  class PollsExtractor
    # Both PollPublishedRecordEvent and PollStartedRecordEvent store answers as JSONs
    def self.parse_answers_json(raw_json)
      JSON.parse(raw_json).map { |a| { text: a["key"], votes: a["numVotes"].to_i } }
    rescue StandardError
      []
    end

    def self.extract(events_doc, logger)
      polls = []
      published_poll_ids = Set.new

      # Primary: PollPublishedRecordEvent (moderator explicitly closed the poll)
      events_doc.xpath("//event[@eventname='PollPublishedRecordEvent']").each do |event|
        poll_id = event.at_xpath("pollId")&.text
        question = event.at_xpath("question")&.text
        next unless question

        answers = parse_answers_json(event.at_xpath("answers")&.text.to_s)
        polls << { id: poll_id, question: question, answers: answers }
        published_poll_ids << poll_id
      end

      # Fallback: reconstruct polls that were started but never explicitly published
      # (e.g. meeting ended while poll was still open)
      started_polls = {}
      events_doc.xpath("//event[@eventname='PollStartedRecordEvent']").each do |event|
        poll_id = event.at_xpath("pollId")&.text
        next if poll_id.nil? || published_poll_ids.include?(poll_id)

        question = event.at_xpath("question")&.text
        next unless question

        # Answers are stored as a JSON array: [{"id":0,"key":"Margerita"}, ...]
        raw_answers = event.at_xpath("answers")&.text
        answer_defs = JSON.parse(raw_answers).each_with_object({}) do |a, h|
          h[a["id"]] = { text: a["key"], votes: 0 }
        end rescue {}

        started_polls[poll_id] = { question: question, answers: answer_defs }
      end

      events_doc.xpath("//event[@eventname='UserRespondedToPollRecordEvent']").each do |event|
        poll_id = event.at_xpath("pollId")&.text
        answer_id = event.at_xpath("answerId")&.text&.to_i
        next unless started_polls.key?(poll_id)
        next unless started_polls[poll_id][:answers].key?(answer_id)

        started_polls[poll_id][:answers][answer_id][:votes] += 1
      end

      started_polls.each do |poll_id, data|
        answers = data[:answers].sort_by { |id, _| id }.map { |_, a| a }
        polls << { id: poll_id, question: data[:question], answers: answers }
      end

      logger.info("Extracted #{polls.length} polls (#{published_poll_ids.size} published, #{started_polls.size} reconstructed)")
      polls.any? ? polls : nil
    end
  end
end
