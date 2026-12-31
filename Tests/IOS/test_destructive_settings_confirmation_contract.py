import json
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


class DestructiveSettingsConfirmationContractTests(unittest.TestCase):
    """Source-level guards for destructive settings confirmation dialogs in HostApp.

    HostApp has no Swift unit-test target, so these keep accidental single-gesture
    delete regressions from silently returning across neural models, imported fonts,
    and saved common phrases.
    """

    def read(self, relative: str) -> str:
        return (ROOT / relative).read_text(encoding="utf-8")

    def test_neural_model_deletion_confirms_before_removing_and_warns_when_active(self):
        source = self.read("Apps/HostApp/NeuralModelSettingsView.swift")
        self.assertNotIn(".onDelete(perform: deleteModels)", source)
        self.assertNotIn("private func deleteModels(", source)
        self.assertIn("@State private var pendingDeleteModel: SongyanLMRuntime.StoredModel?", source)
        self.assertIn(".swipeActions(edge: .trailing, allowsFullSwipe: false)", source)
        self.assertIn("pendingDeleteModel = model", source)
        self.assertIn(".onChange(of: busy)", source)
        self.assertIn(".confirmationDialog(", source)
        self.assertIn("presenting: pendingDeleteModel", source)
        self.assertIn("deleteModel(model)", source)
        self.assertIn('Button(String(localized: "取消"), role: .cancel)', source)
        self.assertIn("if settings.activeModel == model.name", source)
        self.assertIn("删除后会从本机永久移除该模型文件，并关闭当前正在使用的语言模型。", source)
        self.assertIn("删除后会从本机永久移除该模型文件，无法恢复。", source)

    def test_display_fonts_deletion_confirms_from_both_swipe_actions_and_on_delete(self):
        source = self.read("Apps/HostApp/CandidateBarManagementView.swift")
        section = source.split("struct DisplayFontsView: View", 1)[1]
        self.assertIn("@State private var pendingDeleteFont: ImportedFont?", section)
        self.assertIn(".swipeActions(allowsFullSwipe: false)", section)
        self.assertNotIn('{ delete(font) }', section)
        self.assertNotIn("forEach(delete)", section)
        self.assertIn("pendingDeleteFont = font", section)
        self.assertIn("pendingDeleteFont = fonts[first]", section)
        self.assertIn(".onChange(of: busy)", section)
        self.assertIn(".confirmationDialog(", section)
        self.assertIn("presenting: pendingDeleteFont", section)
        self.assertIn('Button(String(localized: "删除字体"), role: .destructive)', section)
        self.assertIn('Button(String(localized: "取消"), role: .cancel)', section)
        self.assertIn("删除后会移除该字体文件，用到它的地方会改用系统字体。", section)

    def test_quick_content_phrase_deletion_confirms_before_deleting(self):
        source = self.read("Apps/HostApp/SymbolCatalogManagementView.swift")
        section = source.split("struct QuickContentManagementView: View", 1)[1].split(
            "// MARK: - Common phrase editing", 1
        )[0]
        self.assertIn("@State private var pendingDeletePhrase: CommonPhrase?", section)
        self.assertIn(".swipeActions(allowsFullSwipe: false)", section)
        self.assertIn("pendingDeletePhrase = phrase", section)
        self.assertIn(".onChange(of: model.isBusy)", section)
        self.assertIn('String(localized: "删除这条常用语？")', section)
        self.assertIn("presenting: pendingDeletePhrase", section)
        self.assertIn("model.deletePhrase(phrase.id)", section)
        self.assertIn('Button(String(localized: "取消"), role: .cancel)', section)
        self.assertIn("Self.deletePreview(for: phrase.text)", section)
        swipe_block = section.split(".swipeActions(allowsFullSwipe: false)", 1)[1].split("if model.content.phrases", 1)[
            0
        ]
        self.assertNotIn("model.deletePhrase(", swipe_block)

    def test_confirmation_dialog_keys_are_translated_in_all_locales(self):
        catalog = json.loads((ROOT / "Resources/Localizable.xcstrings").read_text(encoding="utf-8"))["strings"]
        expected_keys = (
            "删除「%@」？",
            "删除后会从本机永久移除该模型文件，并关闭当前正在使用的语言模型。",
            "删除后会从本机永久移除该模型文件，无法恢复。",
            "删除后会移除该字体文件，用到它的地方会改用系统字体。",
            "删除这条常用语？",
            "将永久删除「%@」，删除后无法恢复。",
        )
        for key in expected_keys:
            self.assertIn(key, catalog)
            localizations = catalog[key]["localizations"]
            for locale in ("zh-Hans", "zh-Hant", "ja", "en"):
                unit = localizations[locale]["stringUnit"]
                self.assertEqual(unit["state"], "translated")
                self.assertTrue(unit["value"].strip())


if __name__ == "__main__":
    unittest.main()
