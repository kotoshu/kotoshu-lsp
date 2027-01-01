# frozen_string_literal: true

require "stringio"
require "spec_helper"

# Rule-pack diagnostics (issues #524, #530): the DiagnosticsBuilder
# mapping and the server's profile/rules selection (workspace settings,
# initializationOptions, environment). The selection tests skip on a
# kotoshu gem without the rule-pack surface (Kotoshu.grammar_result).
RSpec.describe Kotoshu::Lsp::DiagnosticsBuilder do
  describe ".from_rule_findings" do
    let(:finding) do
      {
        rule_id: "ISO_SHALL_NOT_MUST", type: "house_style", severity: "error",
        message: "'Must' is not used for requirements; use 'shall'",
        rationale: "ISO/IEC house style uses shall for requirements",
        wcag: "WCAG 3.1.5 Reading Level (AAA) - advisory",
        start_offset: 12, end_offset: 15, suggestions: ["shall"],
        target_word: "must", line: 1, column: 13
      }
    end

    it "maps a finding to a diagnostic with an exclusive range end" do
      text = "The device must work."
      diag = described_class.from_rule_findings([finding], text).first

      expect(diag[:range]).to eq(start: { line: 0, character: 12 },
                                 end: { line: 0, character: 16 })
      expect(diag[:severity]).to eq(Kotoshu::Lsp::Protocol::DIAGNOSTIC_SEVERITY[:error])
      expect(diag[:code]).to eq("ISO_SHALL_NOT_MUST")
      expect(diag[:source]).to eq("kotoshu-rules")
      expect(diag[:message]).to include("use 'shall'")
      expect(diag[:message]).to include("WCAG 3.1.5 Reading Level (AAA) - advisory")
      expect(diag[:data]).to eq(
        suggestions: ["shall"], rule_id: "ISO_SHALL_NOT_MUST",
        rationale: "ISO/IEC house style uses shall for requirements",
        wcag: "WCAG 3.1.5 Reading Level (AAA) - advisory"
      )
    end

    it "maps warning severity and positions on later lines" do
      finding = { rule_id: "PLAIN_PASSIVE_VOICE", severity: "warning",
                  message: "Passive voice", start_offset: 26, end_offset: 31,
                  suggestions: [] }
      text = "First line.\n\nThe seal was tested."
      diag = described_class.from_rule_findings([finding], text).first

      expect(diag[:severity]).to eq(Kotoshu::Lsp::Protocol::DIAGNOSTIC_SEVERITY[:warning])
      expect(diag[:range]).to eq(start: { line: 2, character: 13 },
                                 end: { line: 2, character: 19 })
      expect(diag[:message]).to eq("Passive voice")
    end

    it "returns no diagnostics for nil or empty findings" do
      expect(described_class.from_rule_findings(nil, "x")).to eq([])
      expect(described_class.from_rule_findings([], "x")).to eq([])
    end
  end
end

RSpec.describe Kotoshu::Lsp::Server do
  def build_server
    described_class.new(input: StringIO.new, output: StringIO.new)
  end

  def profiles_supported?
    Kotoshu.respond_to?(:grammar_result) && Kotoshu.respond_to?(:rule_packs)
  end

  around do |example|
    old = %w[KOTOSHU_LSP_PROFILE KOTOSHU_LSP_RULES].to_h { |k| [k, ENV.fetch(k, nil)] }
    ENV.delete("KOTOSHU_LSP_PROFILE")
    ENV.delete("KOTOSHU_LSP_RULES")
    example.run
  ensure
    old.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  it "reads the profile from initializationOptions" do
    skip "requires a kotoshu gem with the rule-pack surface" unless profiles_supported?

    server = build_server
    server.send(:handle_initialize, { "initializationOptions" => { "profile" => "iso" } })
    diags = server.send(:rule_diagnostics, "file:///doc.adoc",
                        "The device must work.", "en", "asciidoc")
    expect(diags.map { |d| d[:code] }).to include("ISO_SHALL_NOT_MUST")
  end

  it "reads the profile and rules from workspace/didChangeConfiguration" do
    skip "requires a kotoshu gem with the rule-pack surface" unless profiles_supported?

    server = build_server
    server.send(:handle_did_change_configuration,
                { "settings" => { "kotoshu" => { "profile" => "legal" } } })
    diags = server.send(:rule_diagnostics, "file:///doc.txt",
                        "The buyer may not resell the goods.", "en", "plaintext")
    expect(diags.map { |d| d[:code] }).to include("LEGAL_MAY_NOT")

    server.send(:handle_did_change_configuration,
                { "settings" => { "kotoshu" => { "rules" => "PLAIN_CONTRACTIONS" } } })
    diags = server.send(:rule_diagnostics, "file:///doc.txt",
                        "The device can't overheat.", "en", "plaintext")
    expect(diags.map { |d| d[:code] }).to include("PLAIN_CONTRACTIONS")
    expect(diags.first[:data][:wcag]).to include("advisory")
  end

  it "reads KOTOSHU_LSP_PROFILE from the environment" do
    skip "requires a kotoshu gem with the rule-pack surface" unless profiles_supported?

    ENV["KOTOSHU_LSP_PROFILE"] = "oiml"
    server = build_server
    diags = server.send(:rule_diagnostics, "file:///doc.txt",
                        "Shall be kept dry.", "en", "plaintext")
    expect(diags.map { |d| d[:code] }).to include("OIML_AGENT_STATED")
  end

  it "emits no rule diagnostics when no pack is selected" do
    server = build_server
    expect(server.send(:rule_diagnostics, "file:///doc.txt",
                       "The device must work.", "en", "plaintext")).to eq([])
  end

  it "emits no rule diagnostics on a gem without the rule-pack surface" do
    skip "the installed kotoshu gem supports rule profiles" if profiles_supported?

    ENV["KOTOSHU_LSP_PROFILE"] = "iso"
    server = build_server
    expect(server.send(:rule_diagnostics, "file:///doc.txt",
                       "The device must work.", "en", "plaintext")).to eq([])
  end
end
