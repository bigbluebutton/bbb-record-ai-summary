# frozen_string_literal: false

# Loads every extractor of the ai-summary process stage.

require_relative 'extractors/attendees'
require_relative 'extractors/notes'
require_relative 'extractors/polls'
require_relative 'extractors/events'
require_relative 'extractors/transcript'
require_relative 'extractors/summary'
require_relative 'extractors/action_items'
require_relative 'extractors/prompt_sections'
require_relative 'extractors/structured_summary'
require_relative 'extractors/chat'
