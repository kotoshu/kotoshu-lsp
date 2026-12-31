# frozen_string_literal: true

require "spec_helper"

RSpec.describe Kotoshu::Lsp::DiagnosticsBuilder do
  describe ".from_grammar_result" do
    it "maps a replacement edit to a diagnostic over the replaced word" do
      text = "He go to school."
      result = {
        text: text,
        corrected: "He goes to school.",
        edits: [{ start_offset: 3, end_offset: 4, before: "go", after: "goes",
                  label: "$REPLACE_goes", confidence: 1.0 }]
      }

      diagnostics = described_class.from_grammar_result(result, text)

      expect(diagnostics).to eq([
                                  {
                                    range: { start: { line: 0, character: 3 },
                                             end: { line: 0, character: 5 } },
                                    severity: Kotoshu::Lsp::Protocol::DIAGNOSTIC_SEVERITY[:warning],
                                    code: "grammar",
                                    source: "kotoshu-grammar",
                                    message: "Grammar: replace 'go' with 'goes'",
                                    data: { suggestions: ["goes"], label: "$REPLACE_goes" }
                                  }
                                ])
    end

    it "maps a pure insertion to a zero-width diagnostic at the insertion point" do
      text = "He go."
      result = { edits: [{ start_offset: 3, end_offset: 2, before: "", after: "should",
                           label: "$APPEND_should", confidence: 0.9 }] }

      diagnostics = described_class.from_grammar_result(result, text)

      expect(diagnostics.first[:range]).to eq(start: { line: 0, character: 3 },
                                              end: { line: 0, character: 3 })
      expect(diagnostics.first[:message]).to eq("Grammar: insert 'should'")
    end

    it "maps a deletion to the deleted span" do
      text = "He go to school."
      result = { edits: [{ start_offset: 3, end_offset: 4, before: "go", after: "",
                           label: "$DELETE", confidence: 0.8 }] }

      diagnostics = described_class.from_grammar_result(result, text)

      expect(diagnostics.first[:range]).to eq(start: { line: 0, character: 3 },
                                              end: { line: 0, character: 5 })
      expect(diagnostics.first[:message]).to eq("Grammar: delete 'go'")
      expect(diagnostics.first[:data][:suggestions]).to eq([])
    end

    it "reports positions on later lines" do
      text = "He go.\nThey was late."
      result = { edits: [{ start_offset: 12, end_offset: 14, before: "was", after: "were",
                           label: "$REPLACE_were", confidence: 1.0 }] }

      diagnostics = described_class.from_grammar_result(result, text)

      expect(diagnostics.first[:range]).to eq(start: { line: 1, character: 5 },
                                              end: { line: 1, character: 8 })
    end

    it "returns no diagnostics for an empty edit list or nil result" do
      expect(described_class.from_grammar_result({ edits: [] }, "x")).to eq([])
      expect(described_class.from_grammar_result(nil, "x")).to eq([])
    end
  end
end
