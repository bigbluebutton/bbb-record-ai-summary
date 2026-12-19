# frozen_string_literal: true

# Configuration loading shared by every script of the ai-summary format: the
# process and publish scripts, the LLM client, the post_archive transcription
# hook and its providers, and the Docs post_publish hook.
#
# This file is installed as <core>/lib/ai-summary/config.rb and lives in the
# source tree as src/ai-summary/lib/config.rb. Every shipped file is looked up
# relative to this file, in the installed layout first and the source layout
# second, so the same code runs installed and from a checkout.
#
#   AiSummaryConfig.format_config          # ai-summary.yml + /etc override
#   AiSummaryConfig.transcription_config   # transcription.yml + /etc override
#   AiSummaryConfig.log_dir                # BigBlueButton's log directory
#   AiSummaryConfig.recording_dir          # BigBlueButton's recording directory
#   AiSummaryConfig.provider_script(name)  # path of a bundled provider script

require 'yaml'
require 'tmpdir'

unless defined?(AiSummaryConfig)
  module AiSummaryConfig
    # Operator overrides. Only the keys present in an override change; nested
    # sections it does not mention keep their shipped values.
    FORMAT_OVERRIDE_PATH        = '/etc/bigbluebutton/ai-summary.yml'
    TRANSCRIPTION_OVERRIDE_PATH = '/etc/bigbluebutton/post-archive-transcription.yml'
    BBB_OVERRIDE_PATH           = '/etc/bigbluebutton/recording/recording.yml'

    # Used only when BigBlueButton's own properties do not say.
    DEFAULT_LOG_DIR       = '/var/log/bigbluebutton'
    DEFAULT_RECORDING_DIR = '/var/bigbluebutton/recording'

    # Where this file is: as it was required (which keeps a symlinked install
    # looking like an install) and where it really is.
    HOME_DIRS = [File.dirname(File.expand_path(__FILE__)), __dir__].uniq.freeze

    # Locations relative to this file: installed layout first, then the source
    # tree (src/ai-summary.yml and src/config/ are written by the dev harness).
    FORMAT_CONFIG_PATHS = %w[../../scripts/ai-summary.yml ../../ai-summary.yml ../ai-summary.yml].freeze
    TRANSCRIPTION_DIRS  = %w[../transcription ../../scripts/transcription].freeze
    BBB_PROPS_PATHS     = %w[../../scripts/bigbluebutton.yml ../../config/bigbluebutton.yml
                             ../../bigbluebutton.yml].freeze

    # A configuration file that does not parse.
    class Error < StandardError; end

    module_function

    # Recursively merges +override+ into +base+, combining nested hashes
    # key-by-key so that only the keys present in +override+ are changed.
    def deep_merge(base, override)
      base.merge(override) do |_key, base_val, override_val|
        if base_val.is_a?(Hash) && override_val.is_a?(Hash)
          deep_merge(base_val, override_val)
        else
          override_val
        end
      end
    end

    # The first of +relative_paths+ that exists next to this file, or nil.
    def locate(relative_paths)
      HOME_DIRS.each do |home|
        relative_paths.each do |relative|
          path = File.expand_path(relative, home)
          return path if File.exist?(path)
        end
      end
      nil
    end

    # The contents of a YAML file as a hash; {} when the file is missing, empty
    # or not a mapping. A file that does not parse raises, naming the file.
    def load_yaml(path)
      return {} unless path && File.exist?(path)

      data = YAML.safe_load(File.read(path))
      data.is_a?(Hash) ? data : {}
    rescue Psych::Exception => e
      raise Error, "#{path}: #{e.message}"
    end

    # --- ai-summary.yml -----------------------------------------------------

    # Path of the shipped ai-summary.yml, or nil when it is not installed.
    def format_config_path
      locate(FORMAT_CONFIG_PATHS)
    end

    # The operator's /etc/bigbluebutton/ai-summary.yml ({} when there is none).
    def format_override
      load_yaml(FORMAT_OVERRIDE_PATH)
    end

    # The shipped ai-summary.yml with the operator's override merged in.
    def format_config
      deep_merge(load_yaml(format_config_path), format_override)
    end

    # --- transcription.yml --------------------------------------------------

    # The directory holding the transcription providers and transcription.yml.
    def transcription_dir
      locate(TRANSCRIPTION_DIRS)
    end

    # Path of the shipped transcription.yml (it may not exist).
    def transcription_config_path
      dir = transcription_dir
      dir && File.join(dir, 'transcription.yml')
    end

    # The operator's /etc/bigbluebutton/post-archive-transcription.yml.
    def transcription_override
      load_yaml(TRANSCRIPTION_OVERRIDE_PATH)
    end

    # The shipped transcription.yml with the operator's override merged in.
    def transcription_config
      deep_merge(load_yaml(transcription_config_path), transcription_override)
    end

    # Path of a bundled provider script, e.g. provider_script('whisper_cpp.rb').
    def provider_script(name)
      dir = transcription_dir
      dir && File.join(dir, name)
    end

    # --- BigBlueButton directories ------------------------------------------

    # BigBlueButton's recording properties. The recording library's own loader
    # is used when it is loaded and reads the file found here; a provider
    # script, which runs without the library, reads the same two files itself.
    def bbb_props
      @bbb_props ||= begin
        path = locate(BBB_PROPS_PATHS)
        if library_props_file?(path)
          BigBlueButton.read_props
        elsif path
          load_yaml(path).merge(load_yaml(BBB_OVERRIDE_PATH))
        else
          {}
        end
      end
    end

    # True when the loaded recording library reads +path+ (or there is no file
    # of our own to prefer).
    def library_props_file?(path)
      return false unless defined?(BigBlueButton) && BigBlueButton.respond_to?(:read_props) &&
                          BigBlueButton.respond_to?(:rap_scripts_path)

      library_path = File.join(BigBlueButton.rap_scripts_path, 'bigbluebutton.yml')
      path.nil? ? File.exist?(library_path) : File.expand_path(path) == File.expand_path(library_path)
    end

    # Where logs go. Without any BigBlueButton properties (a bare checkout) it
    # is the system temp directory, so a script can still be tried by hand.
    def log_dir
      bbb_props['log_dir'] || (bbb_props.empty? ? Dir.tmpdir : DEFAULT_LOG_DIR)
    end

    def recording_dir
      bbb_props['recording_dir'] || DEFAULT_RECORDING_DIR
    end
  end
end
