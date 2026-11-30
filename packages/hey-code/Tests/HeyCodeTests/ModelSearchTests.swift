import XCTest
@testable import HeyCode

final class ModelSearchTests: XCTestCase {
    @MainActor func testSearchRankingKeepsCatalogOrderForTies() {
        let models = [
            ChatModel(id: "fuzzy", provider: "codex", title: "S__o__n", efforts: []),
            ChatModel(id: "contains", provider: "codex", title: "Parson", efforts: []),
            ChatModel(id: "boundary", provider: "codex", title: "Fooson/Sonic", efforts: []),
            ChatModel(id: "prefix-b", provider: "codex", title: "Sonic", efforts: []),
            ChatModel(id: "prefix-a", provider: "codex", title: "Sonnet", efforts: []),
            ChatModel(id: "provider", provider: "son", title: "Model", efforts: []),
            ChatModel(id: "son", provider: "codex", title: "Other", efforts: []),
            ChatModel(id: "exact", provider: "codex", title: "Son", efforts: []),
        ]
        XCTAssertEqual(ModelPicker.matchingModels(models, query: " SON ").map(\.id), ["exact", "prefix-b", "prefix-a", "boundary", "contains", "provider", "fuzzy"])
        XCTAssertFalse(ModelPicker.matchingModels(models, query: "son").contains { $0.id == "son" }, "Hidden model identifiers do not override display-name and provider search")
        XCTAssertEqual(ModelPicker.matchingModels(models, query: " \t\n ").map(\.id), models.map(\.id))
    }

    @MainActor func testWholeNameAndCrossFieldTokens() {
        let models = [
            ChatModel(id: "extended", provider: "codex", title: "GPT 5.4 Plus", efforts: []),
            ChatModel(id: "exact", provider: "codex", title: "  GPT   5.4  ", efforts: []),
            ChatModel(id: "other", provider: "claude", title: "Sonnet", efforts: []),
        ]
        XCTAssertEqual(ModelPicker.matchingModels(models, query: "gpt \t 5.4").map(\.id), ["exact", "extended"])
        XCTAssertEqual(ModelPicker.matchingModels(models, query: "5.4 codex").map(\.id), ["extended", "exact"])
        XCTAssertEqual(ModelPicker.matchingModels(models, query: "claude snnt").map(\.id), ["other"])
        XCTAssertTrue(ModelPicker.matchingModels(models, query: "claude 5.4").isEmpty)
    }

    @MainActor func testFuzzySearchRequiresThreeCharactersAndPrefersSmallerGaps() {
        let models = [
            ChatModel(id: "a", provider: "codex", title: "S___o___n", efforts: []),
            ChatModel(id: "b", provider: "codex", title: "S_o_n", efforts: []),
            ChatModel(id: "c", provider: "codex", title: "Résumé", efforts: []),
        ]
        XCTAssertEqual(ModelPicker.matchingModels(models, query: "son").map(\.id), ["b", "a"])
        XCTAssertTrue(ModelPicker.matchingModels(models, query: "sn").isEmpty)
        XCTAssertTrue(ModelPicker.matchingModels(models, query: "resume").isEmpty)
        XCTAssertEqual(ModelPicker.matchingModels(models, query: "RÉSUMÉ").map(\.id), ["c"])
    }
}
