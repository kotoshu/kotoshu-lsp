# frozen_string_literal: true

require "logger"
require "json"
require "kotoshu"

module Kotoshu
  module Lsp
    module Protocol
      DIAGNOSTIC_SEVERITY = {
        error: 1,
        warning: 2,
        information: 3,
        hint: 4
      }.freeze

      COMPLETION_TRIGGER_KIND = { invoked: 0, character: 2 }.freeze

      module_function

      def range_from_offsets(text, start_offset, end_offset)
        line_start = line_of(text, start_offset)
        char_start = start_offset - line_begin(text, start_offset)
        line_end = line_of(text, end_offset)
        char_end = end_offset - line_begin(text, end_offset)
        {
          start: { line: line_start, character: char_start },
          end:   { line: line_end, character: char_end }
        }
      end

      def line_of(text, offset)
        text[0...offset].count("\n")
      end

      def line_begin(text, offset)
        return 0 if offset <= 0

        last_nl = text.rindex("\n", offset - 1)
        last_nl ? last_nl + 1 : 0
      end
    end

    class DocumentStore
      def initialize
        @docs = {}
        @mutex = Mutex.new
      end

      def set(uri, text, language_id = nil)
        @mutex.synchronize do
          @docs[uri] = { text: text, language_id: language_id, version: 0 }
        end
      end

      def update(uri, text, version: nil)
        @mutex.synchronize do
          doc = @docs[uri]
          return unless doc

          doc[:text] = text
          doc[:version] = version if version
        end
      end

      def remove(uri)
        @mutex.synchronize { @docs.delete(uri) }
      end

      def get(uri)
        @mutex.synchronize { @docs[uri] }
      end

      def text(uri)
        doc = get(uri)
        doc ? doc[:text] : nil
      end

      # All open [uri, document] pairs, snapshot under the lock.
      def each_open
        @mutex.synchronize { @docs.dup.each { |uri, doc| yield(uri, doc) } }
      end
    end

    class Checker
      def initialize(logger:)
        @logger = logger
        @spellcheckers = {}
        @spellcheckers_mutex = Mutex.new
        @personal_dictionary_words = Set.new
        @personal_dictionary_mtime = nil
      end

      def reset
        @spellcheckers_mutex.synchronize { @spellcheckers.clear }
      end

      def check(text, language:)
        Kotoshu.reset_spellchecker if @spellcheckers.empty?

        checker = checker_for(language)
        return empty_result(text) unless checker

        result = checker.check(text)
        filter_personal_dictionary(result)
        result
      rescue Kotoshu::ResourceNotSetupError => e
        @logger.warn("resource not set up for #{language}: #{e.message}")
        nil
      rescue StandardError => e
        @logger.error("check failed: #{e.class}: #{e.message}")
        nil
      end

      private

      def checker_for(language)
        @spellcheckers_mutex.synchronize do
          @spellcheckers[language] ||= begin
            bundle = Kotoshu::ResourceManager.resolve(language: language)
            Kotoshu::Spellchecker.new(resource_bundle: bundle)
          rescue Kotoshu::ResourceNotSetupError
            Kotoshu.setup(language)
            bundle = Kotoshu::ResourceManager.resolve(language: language)
            Kotoshu::Spellchecker.new(resource_bundle: bundle)
          end
        end
      rescue StandardError => e
        @logger.warn("could not resolve checker for #{language}: #{e.message}")
        nil
      end

      def empty_result(_text)
        Kotoshu::Models::Result::DocumentResult.success
      end

      # Words in the user personal dictionary (~/.config/kotoshu/
      # personal.dic, KOTOSHU_PERSONAL_DIC override) never surface as
      # diagnostics. Reloaded whenever the file mtime changes, so
      # additions from the CLI or an editor take effect on the next
      # check without a server restart.
      def filter_personal_dictionary(result)
        return result unless result.respond_to?(:errors) && result.errors

        personal = personal_dictionary_words
        return result if personal.empty?

        result.errors.reject! { |err| personal.include?(err.word.to_s.downcase) }
        result
      end

      def personal_dictionary_words
        path = Kotoshu::PersonalDictionary.file_path
        mtime = File.exist?(path) ? File.mtime(path) : nil
        if mtime != @personal_dictionary_mtime
          @personal_dictionary_words =
            if mtime
              Kotoshu::PersonalDictionary.words.map(&:downcase).to_set
            else
              Set.new
            end
          @personal_dictionary_mtime = mtime
        end
        @personal_dictionary_words
      end
    end

    class DiagnosticsBuilder
      MAX_SUGGESTIONS_PER_DIAG = 5

      def self.from_result(document_result, full_text, source: "kotoshu")
        return [] unless document_result&.errors

        document_result.errors.map do |err|
          from_word_error(err, full_text, source: source)
        end
      end

      def self.from_word_error(word_error, full_text, source: "kotoshu")
        start_offset = word_error.position || 0
        end_offset = start_offset + word_error.word.length
        range = Protocol.range_from_offsets(full_text, start_offset, end_offset)
        suggestions = word_error.suggestions.first(MAX_SUGGESTIONS_PER_DIAG).map(&:word)

        {
          range: range,
          severity: Protocol::DIAGNOSTIC_SEVERITY[:warning],
          code: "misspelled",
          source: source,
          message: "Misspelled word: #{word_error.word}",
          data: { suggestions: suggestions }
        }
      end

      # Rule-pack findings (Kotoshu.grammar_result, issues #524/#530) as
      # LSP diagnostics. Finding offsets are inclusive; the LSP range end
      # is exclusive. Severity follows the finding (error -> 1, warning ->
      # 2); the code is the stable rule id; the advisory WCAG relation
      # and rationale travel in data and the WCAG relation is named in
      # the message so an editor shows it without custom UI.
      def self.from_rule_findings(findings, full_text, source: "kotoshu-rules")
        Array(findings).map do |finding|
          start_offset = finding[:start_offset].to_i
          exclusive_end = [finding[:end_offset].to_i + 1, start_offset + 1].max
          range = Protocol.range_from_offsets(full_text, start_offset, exclusive_end)
          severity = finding[:severity].to_s == "error" ? :error : :warning
          message = finding[:message].to_s
          wcag = finding[:wcag]
          message = "#{message} (#{wcag})" if wcag && !wcag.empty? && !message.include?(wcag)
          data = { suggestions: Array(finding[:suggestions]),
                   rule_id: finding[:rule_id].to_s }
          data[:rationale] = finding[:rationale] if finding[:rationale]
          data[:wcag] = wcag if wcag
          {
            range: range,
            severity: Protocol::DIAGNOSTIC_SEVERITY[severity],
            code: finding[:rule_id].to_s,
            source: source,
            message: message,
            data: data
          }
        end
      end

      # Neural grammar edits (Kotoshu.grammar_correct result) as LSP
      # diagnostics. The edit spans are inclusive character offsets
      # (+end_offset+ is +start_offset+ - 1 for a pure insertion), so
      # the exclusive range end is +end_offset+ + 1; a pure insertion
      # yields a zero-width range at the insertion point.
      def self.from_grammar_result(corrector_result, full_text, source: "kotoshu-grammar")
        edits = corrector_result && corrector_result[:edits]
        return [] unless edits

        edits.map do |edit|
          start_offset = edit[:start_offset].to_i
          exclusive_end = [edit[:end_offset].to_i + 1, start_offset].max
          range = Protocol.range_from_offsets(full_text, start_offset, exclusive_end)
          after = edit[:after].to_s
          before = edit[:before].to_s
          message = if before.empty?
                      "Grammar: insert '#{after}'"
                    elsif after.empty?
                      "Grammar: delete '#{before}'"
                    else
                      "Grammar: replace '#{before}' with '#{after}'"
                    end
          {
            range: range,
            severity: Protocol::DIAGNOSTIC_SEVERITY[:warning],
            code: "grammar",
            source: source,
            message: message,
            data: { suggestions: after.empty? ? [] : [after], label: edit[:label] }
          }
        end
      end
    end

    class Server
      ADD_TO_PERSONAL_DICTIONARY_COMMAND = "kotoshu.addToPersonalDictionary"

      CAPABILITIES = {
        textDocumentSync: { openClose: true, change: 1, save: false },
        completionProvider: { resolveProvider: false, triggerCharacters: [] },
        codeActionProvider: true,
        hoverProvider: true,
        executeCommandProvider: { commands: [ADD_TO_PERSONAL_DICTIONARY_COMMAND] }
      }.freeze

      attr_reader :documents, :checker

      def initialize(input: $stdin, output: $stdout, logger: nil)
        @input = input
        @output = output
        @logger = logger || self.class.default_logger
        @documents = DocumentStore.new
        @checker = Checker.new(logger: @logger)
        @shutdown_requested = false
        @output_mutex = Mutex.new
        @rule_options = {}
      end

      def self.default_logger
        log_path = ENV.fetch("KOTOSHU_LSP_LOG", nil)
        logger = log_path ? Logger.new(File.open(log_path, "a")) : Logger.new(IO::NULL)
        logger.level = ENV.fetch("KOTOSHU_LSP_LOG_LEVEL", "info").to_i
        logger
      end

      def run
        @logger.info("kotoshu-lsp server starting")
        loop do
          message = read_message
          break if message.nil?
          break if @shutdown_requested && message["method"] != "exit"

          handle(message)
        end
        @logger.info("kotoshu-lsp server exiting")
      rescue Interrupt
        @logger.info("interrupted")
      rescue StandardError => e
        @logger.error("fatal: #{e.class}: #{e.message}")
        @logger.error(e.backtrace.first(15).join("\n"))
        raise
      end

      private

      def handle(message)
        method_name = message["method"]
        params = message["params"] || {}
        id = message["id"]

        case method_name
        when "initialize" then respond(id, handle_initialize(params))
        when "initialized" then log(:info, "client initialized")
        when "shutdown" then @shutdown_requested = true; respond(id, nil)
        when "exit" then @shutdown_requested = true
        when "textDocument/didOpen" then handle_did_open(params)
        when "textDocument/didChange" then handle_did_change(params)
        when "textDocument/didClose" then handle_did_close(params)
        when "workspace/didChangeConfiguration" then handle_did_change_configuration(params)
        when "textDocument/codeAction" then respond(id, handle_code_action(params))
        when "textDocument/hover" then respond(id, handle_hover(params))
        when "textDocument/completion" then respond(id, nil)
        when "workspace/executeCommand" then respond(id, handle_execute_command(params))
        else
          respond_error(id, -32601, "Method not found: #{method_name}") if id
        end
      end

      def handle_initialize(params)
        apply_rule_options(params["initializationOptions"])
        {
          capabilities: CAPABILITIES,
          serverInfo: { name: "kotoshu-lsp", version: Kotoshu::VERSION }
        }
      end

      # workspace/didChangeConfiguration: rule-pack selection from
      # settings.kotoshu.profile / settings.kotoshu.rules (or top-level
      # profile / rules). Republishing makes the change visible at once.
      def handle_did_change_configuration(params)
        settings = params["settings"] || {}
        section = settings["kotoshu"].is_a?(Hash) ? settings["kotoshu"] : settings
        apply_rule_options(section)
        republish_all_diagnostics
      end

      def apply_rule_options(options)
        return unless options.is_a?(Hash)

        @rule_options = {}
        profile = options["profile"] || options[:profile]
        rules = options["rules"] || options[:rules]
        @rule_options[:profile] = profile.to_s if profile && !profile.to_s.empty?
        if rules
          list = rules.is_a?(Array) ? rules.map(&:to_s) : rules.to_s.split(",").map(&:strip)
          list.reject!(&:empty?)
          @rule_options[:rules] = list.length == 1 ? list.first : list unless list.empty?
        end
      end

      # The configured rule-pack selection: workspace settings first, then
      # KOTOSHU_LSP_PROFILE / KOTOSHU_LSP_RULES. Nil when no pack is set.
      def rule_selection
        return @rule_options unless @rule_options.empty?

        profile = ENV.fetch("KOTOSHU_LSP_PROFILE", "").strip
        rules = ENV.fetch("KOTOSHU_LSP_RULES", "").strip
        selection = {}
        selection[:profile] = profile unless profile.empty?
        unless rules.empty?
          list = rules.split(",").map(&:strip).reject(&:empty?)
          selection[:rules] = list.length == 1 ? list.first : list unless list.empty?
        end
        selection
      end

      def rule_profiles_supported?
        Kotoshu.respond_to?(:grammar_result) && Kotoshu.respond_to?(:rule_packs)
      end

      def handle_did_open(params)
        td = params["textDocument"] || {}
        uri = td["uri"]
        text = td["text"] || ""
        language_id = td["languageId"]
        @documents.set(uri, text, language_id)

        publish_diagnostics(uri, text, language_id_for(uri, language_id), language_id)
      end

      def handle_did_change(params)
        td = params["textDocument"] || {}
        uri = td["uri"]
        changes = params["contentChanges"] || []
        new_text = changes.last&.fetch("text")
        return unless new_text

        @documents.update(uri, new_text, version: td["version"])
        doc = @documents.get(uri)
        language_id = doc&.fetch(:language_id, nil)
        publish_diagnostics(uri, new_text, language_id_for(uri, language_id), language_id)
      end

      def handle_did_close(params)
        uri = (params["textDocument"] || {})["uri"]
        @documents.remove(uri)
        send_notification("textDocument/publishDiagnostics", { uri: uri, diagnostics: [] })
      end

      def publish_diagnostics(uri, text, language, language_id = nil)
        result = @checker.check(text, language: language)
        diagnostics = result ? DiagnosticsBuilder.from_result(result, text) : []
        diagnostics += grammar_diagnostics(text, language)
        diagnostics += rule_diagnostics(uri, text, language, language_id)
        send_notification("textDocument/publishDiagnostics",
                          { uri: uri, diagnostics: diagnostics })
      end

      # Rule-pack diagnostics (issues #524/#530): on when a pack is
      # selected (workspace settings or KOTOSHU_LSP_PROFILE /
      # KOTOSHU_LSP_RULES) and the installed kotoshu gem carries the
      # rule-pack surface. The document format follows the language id
      # or file extension (AsciiDoc/Markdown checked on prose only).
      def rule_diagnostics(uri, text, language, language_id)
        selection = rule_selection
        return [] if selection.empty? || !rule_profiles_supported?

        outcome = Kotoshu.grammar_result(text, language: language,
                                               format: rule_format_for(uri, language_id),
                                               **selection)
        DiagnosticsBuilder.from_rule_findings(outcome[:findings], text)
      rescue StandardError => e
        @logger.warn("rule-pack check failed: #{e.class}: #{e.message}")
        []
      end

      def rule_format_for(uri, language_id)
        ext = File.extname(uri.to_s).delete_prefix(".").downcase
        return :asciidoc if %w[asciidoc adoc ad].include?(ext) || language_id.to_s == "asciidoc"
        return :markdown if %w[md markdown mdx].include?(ext) ||
                            %w[markdown].include?(language_id.to_s)

        :plain
      end

      # Neural grammar diagnostics (issue #499): on when a grammar model
      # is present in the gem cache for the language and the installed
      # kotoshu gem carries Kotoshu.grammar_correct; KOTOSHU_LSP_GRAMMAR=0
      # turns it off. Without a model the editor behaves as before.
      def grammar_diagnostics(text, language)
        return [] unless grammar_model_available?(language)

        result = Kotoshu.grammar_correct(text, language: language)
        DiagnosticsBuilder.from_grammar_result(result, text)
      rescue StandardError, LoadError => e
        # LoadError: onnxruntime is an optional gem dependency and may
        # not be installed in the editor's bundle — the grammar pass is
        # then skipped, never fatal to the server.
        @logger.warn("grammar check failed: #{e.class}: #{e.message}")
        []
      end

      def grammar_model_available?(language)
        return false unless Kotoshu.respond_to?(:grammar_correct)
        return false unless ENV.fetch("KOTOSHU_LSP_GRAMMAR", "1") == "1"

        Kotoshu::Grammar::Corrector.model_dir_for(language)
        true
      rescue StandardError
        false
      end

      # Server-side execution of the add-to-personal-dictionary
      # quickfix. Clients that implement the command locally (the VS
      # Code extension does) shadow this; every other LSP client gets
      # it for free. Adding republishes diagnostics for all open
      # documents so the word stops being flagged immediately.
      def handle_execute_command(params)
        case params["command"]
        when ADD_TO_PERSONAL_DICTIONARY_COMMAND
          uri, range = params["arguments"] || []
          word = personal_word_at(uri, range)
          return nil unless word && !word.empty?

          Kotoshu::PersonalDictionary.add_word(word)
          @checker.reset
          republish_all_diagnostics
          nil
        else
          nil
        end
      end

      def personal_word_at(uri, range)
        text = @documents.text(uri)
        return nil unless text && range.is_a?(Hash)

        start = range["start"] || {}
        offset = offset_for_position(text, start["line"] || 0, start["character"] || 0)
        return nil unless offset

        word_at(text, offset)
      end

      def republish_all_diagnostics
        @documents.each_open do |uri, doc|
          language = language_id_for(uri, doc[:language_id])
          publish_diagnostics(uri, doc[:text] || "", language, doc[:language_id])
        end
      end

      def handle_code_action(params)
        td = params["textDocument"] || {}
        uri = td["uri"]
        context = params["context"] || {}
        range = params["range"] || {}

        diags = context["diagnostics"] || []
        actions = []
        diags.each do |diag|
          suggestions = (diag["data"] && diag["data"]["suggestions"]) || []
          suggestions.each_with_index do |word, idx|
            actions << code_action_replace(uri, diag["range"], word, idx.zero?)
          end
          actions << code_action_add_to_personal_dict(uri, diag["range"])
        end
        actions
      end

      def code_action_replace(uri, range, replacement, preferred)
        action = {
          title: "Kotoshu: change to \"#{replacement}\"",
          kind: "quickfix",
          edit: {
            changes: { uri => [{ range: range, newText: replacement }] }
          }
        }
        action[:isPreferred] = true if preferred
        action
      end

      def code_action_add_to_personal_dict(uri, range)
        {
          title: "Kotoshu: add word to personal dictionary",
          kind: "quickfix",
          command: {
            title: "Add to personal dictionary",
            command: ADD_TO_PERSONAL_DICTIONARY_COMMAND,
            arguments: [uri, range]
          }
        }
      end

      def handle_hover(params)
        td = params["textDocument"] || {}
        uri = td["uri"]
        pos = params["position"] || {}
        text = @documents.text(uri)
        return nil unless text

        offset = offset_for_position(text, pos["line"] || 0, pos["character"] || 0)
        return nil unless offset

        word = word_at(text, offset)
        return nil unless word && !word.empty?

        result = @checker.check(word, language: language_id_for(uri, @documents.get(uri)&.fetch(:language_id, nil)))
        err = result&.errors&.first
        return nil unless err

        {
          contents: [
            "Misspelled: `#{err.word}`",
            "Suggestions: #{err.suggestions.first(5).map(&:word).join(', ')}"
          ]
        }
      end

      def word_at(text, offset)
        return "" if offset >= text.length || offset.negative?

        start = offset
        start -= 1 while start > 0 && word_char?(text[start - 1])
        finish = offset
        finish += 1 while finish < text.length && word_char?(text[finish])
        text[start...finish]
      end

      def word_char?(char)
        char =~ /[A-Za-z']/
      end

      def offset_for_position(text, line, character)
        line_starts = [0]
        text.each_char.with_index do |c, i|
          line_starts << (i + 1) if c == "\n"
        end
        return nil unless line < line_starts.size

        line_starts[line] + character
      end

      # The language to check a document as. An editor's language id names a
      # document format ("markdown", "asciidoc", "ruby", ...) rather than a
      # Kotoshu language code: it is only used as-is when Kotoshu supports
      # it (for example "en", "de", "zh-Hans-CN"). Every other id maps
      # through the file extension table, falling back to English.
      def language_id_for(uri, language_id)
        lid = language_id.to_s
        return lid if kotoshu_language_code?(lid)

        ext = File.extname(uri || "").delete_prefix(".").downcase
        EXTENSION_TO_LANG.fetch(ext, nil) || "en"
      end

      def kotoshu_language_code?(language_id)
        return false if language_id.empty?

        @supported_language_codes ||=
          (Kotoshu.respond_to?(:supported_languages) ? Kotoshu.supported_languages : [])
          .map { |code| code.to_s.downcase }
        @supported_language_codes.include?(language_id.downcase)
      rescue StandardError
        false
      end

      EXTENSION_TO_LANG = {
        "md" => "en", "markdown" => "en", "txt" => "en",
        "asciidoc" => "en", "adoc" => "en", "ad" => "en",
        "rb" => "en", "py" => "en", "js" => "en", "ts" => "en",
        "go" => "en", "rs" => "en", "java" => "en"
      }.freeze

      def read_message
        headers = read_headers
        return nil if headers.empty?

        content_length = headers["content-length"].to_i
        return nil if content_length.zero?

        body = @input.read(content_length)
        return nil unless body

        JSON.parse(body)
      rescue JSON::ParserError => e
        @logger.error("malformed JSON message: #{e.message}")
        retry
      end

      def read_headers
        headers = {}
        loop do
          line = @input.gets
          return headers if line.nil?
          line = line.chomp
          break if line.empty?

          key, value = line.split(":", 2)
          headers[key.strip.downcase] = value.strip if value
        end
        headers
      end

      def respond(id, result)
        return unless id

        send_message({ jsonrpc: "2.0", id: id, result: result })
      end

      def respond_error(id, code, message)
        send_message({ jsonrpc: "2.0", id: id, error: { code: code, message: message } })
      end

      def send_notification(method, params)
        send_message({ jsonrpc: "2.0", method: method, params: params })
      end

      def send_message(hash)
        payload = JSON.generate(hash)
        header = "Content-Length: #{payload.bytesize}\r\n\r\n"
        @output_mutex.synchronize do
          @output.write(header)
          @output.write(payload)
          @output.flush
        end
      end

      def log(level, message)
        @logger.public_send(level, message)
      end
    end
  end
end
