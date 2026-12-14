import hashlib
from pathlib import Path
import struct
import unittest


REPO_ROOT = Path(__file__).resolve().parent.parent
VOICEINK_DIR = REPO_ROOT / "VoiceInk"
PBXPROJ = REPO_ROOT / "VoiceInk.xcodeproj" / "project.pbxproj"

LEGACY_APP_ICON_1024_SHA256 = "bf2800c48cde2ca6554f544977fe7cfd818c9e6441c2677123e43a1fd5d52b9e"
LEGACY_MENUBAR_ICON_SHA256 = "de11e5550a84a03094f4cc60c6aff71045b67ccd020d142d6e379795c32ce0b0"


def _png_dimensions(path: Path) -> tuple[int, int]:
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"Not a PNG: {path}"
    width, height = struct.unpack(">II", data[16:24])
    return width, height


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class AutokoeRebrandContractTests(unittest.TestCase):
    def test_pbxproj_identifiers_product_names_and_schemes(self):
        pbxproj = PBXPROJ.read_text(encoding="utf-8")
        for expected in (
            "LOCAL_APP_BUNDLE_IDENTIFIER = com.ryoyayahagi.Autokoe.dev;",
            "LOCAL_APP_BUNDLE_IDENTIFIER = com.ryoyayahagi.Autokoe;",
            "PRODUCT_BUNDLE_IDENTIFIER = com.ryoyayahagi.AutokoeTests;",
            "PRODUCT_BUNDLE_IDENTIFIER = com.ryoyayahagi.AutokoeUITests;",
            'PRODUCT_NAME = "Autokoe Dev";',
            "PRODUCT_NAME = Autokoe;",
            'INFOPLIST_KEY_CFBundleDisplayName = "Autokoe Dev";',
            "INFOPLIST_KEY_CFBundleDisplayName = Autokoe;",
            'TEST_HOST = "$(BUILT_PRODUCTS_DIR)/Autokoe Dev.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/Autokoe Dev";',
            'TEST_HOST = "$(BUILT_PRODUCTS_DIR)/Autokoe.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/Autokoe";',
        ):
            self.assertIn(expected, pbxproj)

        self.assertNotIn("com.prakashjoshipax.VoiceInk", pbxproj)

        schemes_dir = REPO_ROOT / "VoiceInk.xcodeproj" / "xcshareddata" / "xcschemes"
        self.assertTrue((schemes_dir / "Autokoe.xcscheme").is_file())
        self.assertTrue((schemes_dir / "VoiceInk.xcscheme").is_file())

    def test_local_build_makefile_scripts_info_plist_and_entitlements(self):
        xcconfig = (REPO_ROOT / "LocalBuild.xcconfig").read_text(encoding="utf-8")
        self.assertIn("DEVELOPMENT_TEAM = 2L6CD9CNHL", xcconfig)
        self.assertIn("LOCAL_APP_BUNDLE_IDENTIFIER = com.ryoyayahagi.Autokoe", xcconfig)

        makefile = (REPO_ROOT / "Makefile").read_text(encoding="utf-8")
        self.assertIn("RUN_APP_NAME ?= Autokoe", makefile)
        self.assertIn("RUN_APP_NAME = Autokoe Dev", makefile)
        self.assertIn("Autokoe.app", makefile)

        package_dmg = (REPO_ROOT / "scripts" / "package-dmg.sh").read_text(encoding="utf-8")
        self.assertIn("Autokoe.app", package_dmg)
        self.assertIn("Autokoe.dmg", package_dmg)
        self.assertIn("RyoyaYahagi/Autokoe", package_dmg)

        personal_dmg = (REPO_ROOT / "scripts" / "build-personal-dmg.sh").read_text(encoding="utf-8")
        self.assertIn("Autokoe.app", personal_dmg)
        self.assertIn("Autokoe.dmg", personal_dmg)

        info_plist = (VOICEINK_DIR / "Info.plist").read_text(encoding="utf-8")
        self.assertIn("Autokoe", info_plist)
        self.assertNotIn("VoiceInk", info_plist)

        for name in ("VoiceInk.entitlements", "VoiceInk.debug.entitlements"):
            content = (VOICEINK_DIR / name).read_text(encoding="utf-8")
            self.assertNotIn("com.prakashjoshipax.VoiceInk", content)
            self.assertNotIn("-spks", content)
            self.assertNotIn("-spki", content)
            self.assertIn("$(AppIdentifierPrefix)com.ryoyayahagi.Autokoe", content)

        local_ent = (VOICEINK_DIR / "VoiceInk.local.entitlements").read_text(encoding="utf-8")
        self.assertIn("com.apple.security.cs.disable-library-validation", local_ent)

    def test_storage_separation_and_legacy_data_migration(self):
        app_dirs = (VOICEINK_DIR / "Infrastructure" / "Persistence" / "AppDirectories.swift").read_text(
            encoding="utf-8"
        )
        self.assertIn('static let folderName = "com.ryoyayahagi.Autokoe"', app_dirs)
        self.assertIn('static let legacyFolderName = "com.ryoyayahagi.VoiceInk"', app_dirs)

        migrator = VOICEINK_DIR / "Infrastructure" / "Persistence" / "LegacyVoiceInkDataMigrator.swift"
        self.assertTrue(migrator.is_file(), "LegacyVoiceInkDataMigrator.swift must exist")
        migrator_text = migrator.read_text(encoding="utf-8")
        for token in (
            "AppDirectories.legacyFolderName",
            "default.store",
            "dictionary.store",
            "stats.store",
            "Recordings",
            "DictionaryBackups",
            "LocalHaas",
            "CustomSounds",
        ):
            self.assertIn(token, migrator_text)

        app_swift = (VOICEINK_DIR / "App" / "VoiceInk.swift").read_text(encoding="utf-8")
        migrator_idx = app_swift.find("LegacyVoiceInkDataMigrator.migrateIfNeeded()")
        container_idx = app_swift.find("createPersistentContainer")
        self.assertGreater(migrator_idx, 0, "LegacyVoiceInkDataMigrator.migrateIfNeeded() must be called in init()")
        self.assertLess(migrator_idx, container_idx, "Migration must run before opening SwiftData stores")

        local_haas = (VOICEINK_DIR / "App" / "Configuration" / "LocalHaasRuntime.swift").read_text(encoding="utf-8")
        self.assertIn("AppDirectories.data", local_haas)

        custom_sound = (VOICEINK_DIR / "Infrastructure" / "Audio" / "CustomSoundManager.swift").read_text(
            encoding="utf-8"
        )
        self.assertIn("AppDirectories", custom_sound)
        self.assertNotIn('appendingPathComponent("VoiceInk/CustomSounds")', custom_sound)

        fork_swift = (VOICEINK_DIR / "App" / "VoiceInk+Fork.swift").read_text(encoding="utf-8")
        self.assertIn("com.ryoyayahagi.VoiceInk", fork_swift)
        self.assertIn("com.prakashjoshipax.VoiceInk", fork_swift)

    def test_user_facing_strings_and_logger_subsystem(self):
        for swift_file in sorted(VOICEINK_DIR.rglob("*.swift")):
            text = swift_file.read_text(encoding="utf-8")
            self.assertNotIn(
                'subsystem: "com.prakashjoshipax.voiceink"',
                text,
                f"Legacy logger subsystem in {swift_file.relative_to(REPO_ROOT)}",
            )

        log_exporter = (VOICEINK_DIR / "Infrastructure" / "Diagnostics" / "LogExporter.swift").read_text(
            encoding="utf-8"
        )
        self.assertIn('subsystem = "com.ryoyayahagi.autokoe"', log_exporter)
        self.assertIn("Autokoe_Logs_", log_exporter)

        menu_bar = (VOICEINK_DIR / "App" / "MenuBar" / "MenuBarView.swift").read_text(encoding="utf-8")
        self.assertIn('Button("Quit Autokoe")', menu_bar)
        self.assertNotIn("Quit VoiceInk", menu_bar)

        dict_panel = (VOICEINK_DIR / "Features" / "Dictionary" / "Views" / "DictionaryFilePanelService.swift").read_text(
            encoding="utf-8"
        )
        self.assertIn("Autokoe_Dictionary.json", dict_panel)

        window_mgr = (VOICEINK_DIR / "App" / "Windows" / "WindowManager.swift").read_text(encoding="utf-8")
        self.assertIn('window.title = "Autokoe"', window_mgr)

        app_swift = (VOICEINK_DIR / "App" / "VoiceInk.swift").read_text(encoding="utf-8")
        self.assertIn('Window("Autokoe"', app_swift)

        toggle_intent = (VOICEINK_DIR / "App" / "AppIntents" / "ToggleMiniRecorderIntent.swift").read_text(
            encoding="utf-8"
        )
        self.assertIn("Autokoe", toggle_intent)
        self.assertNotIn("VoiceInk", toggle_intent)

    def test_icons_replaced_and_unused_nvidia_logo_removed(self):
        assets = VOICEINK_DIR / "Assets.xcassets"
        self.assertFalse((assets / "nvidia-logo.imageset").exists(), "Unused nvidia-logo.imageset should be removed")

        app_icon_dir = assets / "AppIcon.appiconset"
        for size in (16, 32, 64, 128, 256, 512, 1024):
            png = app_icon_dir / f"{size}-mac.png"
            self.assertTrue(png.is_file(), f"Missing {png.name}")
            self.assertEqual(_png_dimensions(png), (size, size))

        self.assertNotEqual(_sha256(app_icon_dir / "1024-mac.png"), LEGACY_APP_ICON_1024_SHA256)

        menubar_png = assets / "menuBarIcon.imageset" / "menuBarIcon.png"
        self.assertTrue(menubar_png.is_file())
        self.assertNotEqual(_sha256(menubar_png), LEGACY_MENUBAR_ICON_SHA256)

    def test_readme_license_and_notice(self):
        license_text = (REPO_ROOT / "LICENSE").read_text(encoding="utf-8")
        self.assertIn("GNU GENERAL PUBLIC LICENSE", license_text)
        self.assertIn("Version 3, 29 June 2007", license_text)

        notice_path = REPO_ROOT / "NOTICE"
        self.assertTrue(notice_path.is_file(), "NOTICE file must exist")
        notice = notice_path.read_text(encoding="utf-8")
        for expected in (
            "Beingpax/VoiceInk",
            "Prakash Joshi",
            "GPL-3.0",
            "Autokoe",
            "Third Intelligence",
            "sakasegawa",
            "Horizon",
            "speech",
        ):
            self.assertIn(expected, notice)

        attribution = (REPO_ROOT / "runtime" / "local-haas" / "licenses" / "Haas-ja-ATTRIBUTION").read_text(
            encoding="utf-8"
        )
        self.assertIn("Autokoe attribution notice", attribution)
        self.assertNotIn("VoiceInk attribution notice", attribution)

        readme = (REPO_ROOT / "README.md").read_text(encoding="utf-8")
        for expected in (
            "<h1>Autokoe</h1>",
            "Beingpax/VoiceInk",
            "GPL-3.0",
            "Third Intelligence",
            "https://huggingface.co/third-intelligence/Haas-ja-v1.0",
            "Horizon",
            "mmBERT-small",
            "AutoLearn",
            "com.ryoyayahagi.VoiceInk",
            "com.ryoyayahagi.Autokoe",
            "make local",
            "prepare-local-haas-runtime.py",
        ):
            self.assertIn(expected, readme)


if __name__ == "__main__":
    unittest.main()
