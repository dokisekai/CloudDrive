#!/usr/bin/env python3
"""Validate shared translation catalogs, native extension resources and real language discovery."""
from collections import Counter
from pathlib import Path
import json
import plistlib
import re
import subprocess
import shutil
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "Sources/CloudDrive"
SUPPORT = ROOT / "Sources/CloudDriveSupport"
CATALOGS = SUPPORT / "Localization"
PROVIDER = ROOT / "Sources/CloudDriveFileProvider"
QUICK = ROOT / "Sources/CloudDriveQuickAction"
CJK = re.compile(r"[\u3400-\u9fff]")
ENTRY = re.compile(r'^\s*"((?:\\.|[^"\\])*)"\s*=\s*"((?:\\.|[^"\\])*)";', re.M)
FORMAT = re.compile(r'%(?!%)(?:\d+\$)?(?:[-+0#]*\d*(?:\.\d+)?)?(?:ll|l|z)?[@diufFeEgGxXosc]')
def read_plist(path):
    return plistlib.loads(subprocess.check_output(["/usr/bin/plutil", "-convert", "xml1", "-o", "-", str(path)]))
def entries(path):
    return [(json.loads('"'+k+'"'), json.loads('"'+v+'"')) for k,v in ENTRY.findall(path.read_text())]
def locale_dirs(root):
    return {p.stem for p in root.glob("*.lproj")}
def locales():
    return locale_dirs(CATALOGS)
def tables():
    return {lang: dict(entries(CATALOGS/(lang+".lproj")/"Localizable.strings")) for lang in locales()}
def placeholders(value):
    return Counter(FORMAT.findall(value.replace("%%"," ")))
def compile_swift(main, files, args=()):
    with tempfile.TemporaryDirectory(prefix="clouddrive-localization-") as d:
        directory=Path(d); source=directory/"main.swift"; exe=directory/"test"
        source.write_text(main)
        subprocess.run(["/usr/bin/swiftc", *map(str,files),str(source),"-o",str(exe)],check=True)
        subprocess.run([str(exe),*map(str,args)],check=True)

class LocalizationTests(unittest.TestCase):
    def test_catalog_parity_formats_and_duplicates(self):
        ts=tables()
        self.assertIn("en",ts)
        self.assertIn("zh-Hans",ts)
        en=ts["en"]
        self.assertGreaterEqual(len(en),1287)
        for lang,table in ts.items():
            raw=entries(CATALOGS/(lang+".lproj")/"Localizable.strings")
            self.assertEqual(len(raw),len(table),f"Duplicate {lang} key")
            self.assertEqual(set(table),set(en),lang)
            self.assertTrue(all(v for v in table.values()),lang)
            for key in en:
                self.assertEqual(placeholders(en[key]),placeholders(table[key]),f"{lang}/{key}")
                self.assertFalse(CJK.search(en[key]),key)

    def test_security_message_semantics_and_no_bidi_overrides(self):
        en=tables()["en"]
        self.assertIn("cannot mount directly",en["ui.encrypted_vault.ba87533671"])
        self.assertEqual(en["ui.restore_completed.4dc38eab85"],"Show Completed Transfers")
        self.assertIn("new password",en["change_pwd_subtitle"])
        self.assertIn("local Keychain",en["change_pwd_subtitle"])
        mounted=en["ui.arg_is_mounted_unmount_it_before_removing_the_local_.642689e031"]
        removal=en["ui.permanently_remove_the_local_library_arg_this_remove.16f06ca980"]
        for text in [mounted,removal]:
            for required in ["configuration","credentials","database","cache"]:
                self.assertIn(required,text)
        self.assertIn("cannot be restored",removal)
        self.assertIn("Cloud files are not deleted",removal)
        self.assertIn("encrypted data in the cloud cannot be recovered",en["vault_password_warning"])
        verify=en["ui.read_only_verification_deletion_intent_is_retained_a.d4f802d1b1"]
        for required in ["Read-only verification", "deletion intent is retained", "will not be reissued", "Requeuing the task", "local record"]:
            self.assertIn(required,verify)
        blockedKeys=["ui.deletion_blocked_remote_folder_contains_items_outsid.1b95f58102","ui.deletion_blocked_remote_folder_contains_items_outsid.d11b4fdbc1"]
        for lang,table in tables().items():
            self.assertEqual(table[blockedKeys[0]],table[blockedKeys[1]],f"Conflicting blocked-deletion warnings in {lang}")
        for required in ["outside the saved snapshot","No remote data was deleted","local queue record"]:
            self.assertIn(required,en[blockedKeys[0]])
        # Direction overrides/embeddings can hide or reorder security-critical paths.
        # Natural RTL characters and Persian ZWNJ remain permitted. Display-level
        # isolation of untrusted filenames is separate and requires real RTL GUI tests.
        bad={chr(n) for n in range(0x202A,0x202F)}
        for root in [CATALOGS,APP,PROVIDER,QUICK]:
            for path in root.glob("*.lproj/*.strings"):
                for key,value in entries(path):
                    self.assertFalse(bad.intersection(value),f"Unexpected bidi control {path}/{key}")

    def test_no_inline_bilingual_switch_and_literal_keys(self):
        en=tables()["en"]; missing=[]; hardcoded=[]
        for p in (ROOT/"Sources").rglob("*.swift"):
            source=p.read_text()
            if p.is_relative_to(APP):
                self.assertIsNone(re.search(r'\bUIL\s*\(',source),str(p))
                for key in re.findall(r'\b(?:L|tr|appPresentationError)\("([^"]+)"',source):
                    if key not in en:missing.append((str(p.relative_to(ROOT)),key))
                for n,line in enumerate(source.splitlines(),1):
                    if line.lstrip().startswith("//"):
                        continue
                    if re.search(r'\b(?:Text|Button|Label|Picker|Toggle|TextField|SecureField|Menu)\(\s*"[^"]*[\u3400-\u9fff]',line):
                        if "Copyright © 2026" not in line:
                            hardcoded.append((str(p.relative_to(ROOT)),n,line.strip()))
            if p.name=="VFSErrorBridge.swift":
                for key in re.findall(r'\blocalized\("([^"]+)"',source):
                    if key not in en: missing.append((str(p.relative_to(ROOT)),key))
        self.assertEqual(missing,[])
        self.assertEqual(hardcoded,[])
        browser=(APP/"Features/Vaults/VaultFileBrowserView.swift").read_text()
        self.assertNotIn('"重新连接"',browser)
        self.assertNotIn('?? "云端"',(APP/"Features/Activity/SyncActivityView.swift").read_text())
        provider=(PROVIDER/"Operations/FileProviderExtension+CustomAction.swift").read_text()
        self.assertIn('localizedString(forKey: "quick_sync_toggle_unavailable"',provider)
        self.assertNotIn('此文件当前不能切换忽略同步',provider)
        activity=(APP/"Features/Activity/SyncActivityView.swift").read_text()
        self.assertIn("Label(auditActionLabel(entry)",activity)
        ignore=(APP/"Features/Settings/IgnoreSettingsView.swift").read_text()
        self.assertIn("localizedBuiltinRuleComment(rule.pattern",ignore)
        self.assertIn("localizedDeveloperPreset(category)",ignore)

    def test_runtime_log_templates_and_historical_identities(self):
        call=re.compile(r"(?:\b(?:logInfo|logError|logWarning|logDebug|logSuccess|print|NSLog|os_log|debugPrint)\s*\(|\.(?:debug|info|warning|error|success|log)\s*\()")
        leftovers=[]
        for p in (ROOT/"Sources").rglob("*.swift"):
            lines=p.read_text().splitlines()
            for n,line in enumerate(lines):
                if line.lstrip().startswith("//") or not re.search(r'"[^"\n]*[\u3400-\u9fff]',line):
                    continue
                if call.search(line) or (line.lstrip().startswith('"') and call.search(" ".join(lines[max(0,n-3):n+1]))):
                    leftovers.append((str(p.relative_to(ROOT)),n+1,line.strip()))
        self.assertEqual(leftovers,[])
        enums=ROOT/"Sources/CloudDriveVFS/Operations/Enums"
        compile_swift("""
import Foundation
precondition(FileOperationType.create.rawValue == "创建")
precondition(FileOperationStatus.pending.rawValue == "等待中")
precondition(FileOperationType.upload.logName == "UPLOAD")
precondition(FileOperationType.rename.logName == "RENAME")
precondition(FileOperationStatus.failed.logName == "FAILED")
precondition(FileOperationPhase.queued.logDescription == "Queued")
precondition(FileOperationPhase.transferring(progress: 0.5, transferredBytes: 1, totalBytes: 2).logDescription == "Transferring (50%)")
print("Legacy Codable values and English diagnostic names verified.")
""",[enums/n for n in ["FileOperationType.swift","FileOperationStatus.swift","FileOperationPhase.swift"]])

    def test_builtin_rule_coverage(self):
        engine=(ROOT/"Sources/CloudDriveVFS/Rules/IgnoreRuleEngine.swift").read_text()
        patterns=set(re.findall(r'IgnoreRule\(pattern: "([^"]+)", source: \.builtin',engine))
        manager=(APP/"Presentation/LocalizationManager.swift").read_text()
        adapter=manager.split("func localizedBuiltinRuleComment",1)[1].split("func localizedDeveloperPreset",1)[0]
        self.assertEqual(patterns,set(re.findall(r'case "([^"]+)":',adapter)))
        presets=engine.split("public static let developerPresets",1)[1].split("// MARK:",1)[0]
        categories={x for x in re.findall(r'^\s*"([^"]+)": \[',presets,re.M) if CJK.search(x)}
        self.assertEqual(categories,set(re.findall(r'case "([^"]+)":',manager.split("func localizedDeveloperPreset",1)[1])))

    def test_add_language_scaffold(self):
        with tempfile.TemporaryDirectory(prefix="clouddrive-language-scaffold-") as directory:
            stage=Path(directory)
            for parent,files in [
                (CATALOGS,["Localizable.strings","Localizable.stringsdict"]),
                (APP,["InfoPlist.strings"]),
                (PROVIDER,["InfoPlist.strings","Localizable.strings"]),
                (QUICK,["InfoPlist.strings","Localizable.strings"])
            ]:
                for name in files:
                    source=parent/"en.lproj"/name
                    dest=stage/source.relative_to(ROOT);dest.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(source,dest)
            for path in ["scripts/add-language.py","CloudDrive.xcodeproj/project.pbxproj","docs/development/localization-plan.json","Package.swift"]:
                dest=stage/path;dest.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(ROOT/path,dest)
            script=str(stage/"scripts/add-language.py")
            subprocess.run([sys.executable,script,"ja","--dry-run"],check=True)
            self.assertFalse((stage/".build/l10n-drafts/ja").exists())
            subprocess.run([sys.executable,script,"ja"],check=True)
            self.assertTrue((stage/".build/l10n-drafts/ja/shared/Localizable.strings").is_file())
            self.assertFalse((stage/"Sources/CloudDriveSupport/Localization/ja.lproj").exists())
            result=subprocess.run([sys.executable,script,"ja","--import-reviewed"],capture_output=True)
            self.assertNotEqual(result.returncode,0,"Unreviewed template must not activate")
            # Even a review marker must not let an untranslated English template masquerade as Japanese.
            def review(lang):
                (stage/".build/l10n-drafts"/lang/"review.json").write_text(json.dumps({
                    "locale":lang,"approved_for_candidate":True,"translation_review":"Synthetic test only",
                    "security_review":"Synthetic test only","identical_strings_review":"Synthetic test only"
                }))
            review("ja")
            result=subprocess.run([sys.executable,script,"ja","--import-reviewed"],capture_output=True)
            self.assertNotEqual(result.returncode,0)
            self.assertFalse((stage/"Sources/CloudDriveSupport/Localization/ja.lproj").exists())
            # Test regional English import on the disposable project; legitimate identical terms remain allowed.
            subprocess.run([sys.executable,script,"en-AU"],check=True)
            review("en-AU")
            review_path=stage/".build/l10n-drafts/en-AU/review.json"
            review_value=json.loads(review_path.read_text());review_value["cldr_cardinal_categories"]=["one","other"];review_path.write_text(json.dumps(review_value))
            subprocess.run([sys.executable,script,"en-AU","--import-reviewed"],check=True)
            self.assertTrue((stage/"Sources/CloudDriveSupport/Localization/en-AU.lproj/Localizable.stringsdict").is_file())
            project=stage/"CloudDrive.xcodeproj/project.pbxproj"
            self.assertIn('"en-AU"',project.read_text())
            subprocess.run(["/usr/bin/plutil","-lint",str(project)],check=True)

    def test_cldr_plan_and_plural_families(self):
        plan=json.loads((ROOT/"docs/development/localization-plan.json").read_text())
        self.assertEqual(len(plan["locales"]),80)
        self.assertEqual(Counter(x["tier"] for x in plan["locales"]),{"core":30,"extended":30,"additional":20})
        self.assertEqual({x["locale"] for x in plan["locales"] if x["direction"]=="rtl"},{"ar","he","fa","ur"})
        english=read_plist(CATALOGS/"en.lproj"/"Localizable.stringsdict")
        self.assertEqual(len(english),12)
        for lang in locales():
            canonical={"en":"en-US","zh-Hans":"zh-CN"}.get(lang,lang)
            expected=next((set(x["cardinalPluralCategories"]) for x in plan["locales"] if x["locale"]==canonical),{"other"})
            table=read_plist(CATALOGS/(lang+".lproj")/"Localizable.stringsdict")
            self.assertEqual(set(table),set(english))
            for key,entry in table.items():
                self.assertEqual(entry["NSStringLocalizedFormatKey"],"%#@count@")
                var=entry["count"]
                self.assertEqual(var["NSStringFormatValueTypeKey"],"d")
                self.assertTrue(expected<=set(var),f"{lang}/{key} missing CLDR categories")

    def test_dynamic_language_catalog_and_fallback(self):
        with tempfile.TemporaryDirectory(prefix="clouddrive-language-bundle-") as directory:
            bundle=Path(directory)/"Catalog.bundle"
            resources=bundle/"Contents/Resources"
            resources.mkdir(parents=True)
            (bundle/"Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier":"net.aabg.localization-test","CFBundleDevelopmentRegion":"en","CFBundlePackageType":"BNDL"}))
            for lang in ["en","zh-Hans"]:
                dest=resources/(lang+".lproj")
                dest.mkdir()
                data=(CATALOGS/(lang+".lproj")/"Localizable.strings").read_text()
                shutil.copy2(CATALOGS/(lang+".lproj")/"Localizable.stringsdict",dest/"Localizable.stringsdict")
                (dest/"Localizable.strings").write_text(data+'\n"test_ordered" = "%1$@ / %2$@";\n')
            fr=resources/"fr.lproj";fr.mkdir()
            (fr/"Localizable.strings").write_text('"cancel" = "Annuler";\n"test_ordered" = "%2$@ puis %1$@";\n')
            for trial in ["zh-CN","zh-TW","zh-HK","en-US","en-GB","es-ES","es-419","pt-BR","pt-PT","he","nb","id"]:
                dest=resources/(trial+".lproj");dest.mkdir()
                (dest/"Localizable.strings").write_text('"cancel" = "Test";\n')
            compile_swift("""
import Foundation
let bundle = Bundle(url: URL(fileURLWithPath: CommandLine.arguments[1]))!
let catalog = LocalizationCatalog(bundle: bundle)
let fr = AppLanguage(rawValue: "fr")!
precondition(catalog.availableLanguages.contains(fr))
precondition(catalog.systemLanguage(["fr-FR","en-US"]) == fr)
precondition(catalog.systemLanguage(["zh-Hant-TW","en-US"]).rawValue == "zh-TW")
precondition(catalog.systemLanguage(["en-GB","zh-Hans"]).rawValue == "en-GB")
precondition(AppLanguage(rawValue:"EN_us")?.rawValue == "en-US")
precondition(AppLanguage(rawValue:"iw-IL")?.rawValue == "he-IL")
precondition(AppLanguage(rawValue:"en--US") == nil)
precondition(AppLanguage(rawValue:"中文") == nil)
precondition(catalog.systemLanguage(["iw-IL","en-US"]).rawValue == "he")
precondition(catalog.systemLanguage(["in-ID","en-US"]).rawValue == "id")
precondition(catalog.systemLanguage(["no-NO","en-US"]).rawValue == "nb")
precondition(catalog.text("cancel", language:AppLanguage(rawValue:"fr-CA")!) == "Annuler")
precondition(AppLanguage.matchingLanguage("es-MX",available:catalog.availableLanguages)?.rawValue == "es-419")
precondition(catalog.systemLanguage(["ja-JP","zh-Hans"]) == .chinese)
precondition(catalog.systemLanguage(["ja-JP","it-IT"]) == .english)
precondition(catalog.systemLanguage(["es-MX","en"]).rawValue == "es-419")
precondition(catalog.systemLanguage(["pt-AO","en"]).rawValue == "pt-PT")
precondition(catalog.systemLanguage(["zh-Hant-HK","en"]).rawValue == "zh-HK")
precondition(AppLanguage(rawValue:"ar")!.isRightToLeft && AppLanguage(rawValue:"he")!.isRightToLeft && AppLanguage(rawValue:"fa")!.isRightToLeft && AppLanguage(rawValue:"ur")!.isRightToLeft)
precondition(!AppLanguage(rawValue:"en-GB")!.isRightToLeft)
precondition(catalog.text("cache_pinned_items_unit",language:.english,arguments:[1]) == "1 item")
precondition(catalog.text("cache_pinned_items_unit",language:.english,arguments:[2]) == "2 items")
precondition(catalog.systemLanguage([]) == .english)
precondition(catalog.fileSize(1024, language:fr) != catalog.fileSize(1024, language:.english))
precondition(catalog.percent(0.5, digits:0, language:fr) != catalog.percent(0.5, digits:0, language:.english))
let maliciousName = "invoice" + String(UnicodeScalar(0x202E)!) + "txt"
let isolated = LocalizationCatalog.isolatedConfirmationName(maliciousName)
precondition(isolated.unicodeScalars.first?.value == 0x2068 && isolated.unicodeScalars.last?.value == 0x2069)
precondition(!isolated.unicodeScalars.contains { $0.value == 0x202E })
precondition(isolated.contains("202E") && maliciousName.unicodeScalars.contains { $0.value == 0x202E })
precondition(catalog.text("cancel", language: fr) == "Annuler")
precondition(catalog.text("app_name", language: fr) == "CloudDrive")
precondition(catalog.text("test_ordered", language: fr, arguments: ["first","second"]) == "second puis first")
precondition(catalog.text("test_ordered", language: .english, arguments: ["first","second"]) == "first / second")
precondition(catalog.text("missing_key", language: fr) == "missing_key")
precondition(AppLanguage(rawValue:"system") == .system)
precondition(AppLanguage(rawValue:"zh-Hans") == .chinese)
precondition(AppLanguage(rawValue:"en") == .english)
print("Discovered an added French bundle, reordered placeholders, and verified English fallback.")
""",[SUPPORT/"LocalizationCatalog.swift"],[bundle])

    def test_native_extension_strings_and_all_languages(self):
        self.assertEqual(locale_dirs(APP),locales())
        self.assertEqual(locale_dirs(PROVIDER),locales())
        self.assertEqual(locale_dirs(QUICK),locales())
        info=read_plist(PROVIDER/"Info.plist")
        ext=info["NSExtension"]
        names=[a["NSExtensionFileProviderActionName"] for a in ext["NSExtensionFileProviderActions"]]
        names += [d["Label"] for d in ext["NSFileProviderDecorations"]]
        for interaction in info["NSFileProviderUserInteractions"]:
            alert=interaction["Alert"]
            names += [alert["LocalizedTitle"],alert["LocalizedSubTitle"]]
            names += list(alert.get("LocalizedRecoveryOptions",{}).values())
        objc=(QUICK/"ActionRequestHandler.m").read_text()
        errorKeys=set(re.findall(r'failure:@"([^"]+)"',objc))
        self.assertTrue(errorKeys)
        for lang in locales():
            provider_root=PROVIDER/(lang+".lproj")
            self.assertEqual(read_plist(provider_root/"Localizable.strings"),read_plist(provider_root/"InfoPlist.strings"),f"Divergent Provider native resources: {lang}")
            quick_root=QUICK/(lang+".lproj")
            quick_info=read_plist(quick_root/"InfoPlist.strings")
            quick_local=read_plist(quick_root/"Localizable.strings")
            for key in ["CFBundleDisplayName","NSExtensionServiceFinderPreviewLabel","Toggle CloudDrive Sync"]:
                self.assertEqual(quick_info[key],quick_local["Toggle CloudDrive Sync"],f"Inconsistent Quick Action title: {lang}/{key}")
            for table in ["Localizable.strings","InfoPlist.strings"]:
                values=read_plist(PROVIDER/(lang+".lproj")/table)
                # The confirmation must name the actual, localized Finder action.
                self.assertIn(values["Ignore Sync"], values["Use the Ignore Sync action"],lang)
                self.assertEqual(placeholders(values["quick_sync_toggle_unavailable"]), Counter({"%1$@": 1, "%2$@": 1}),lang)
                self.assertTrue(values["quick_sync_toggle_unavailable"],lang)
                self.assertNotIn("Use the Do Not Sync action",values,lang)
                for name in names:
                    self.assertTrue(values.get(name),f"{lang}/{name}")
                    if lang=="en":self.assertEqual(values[name],name)
                    if lang=="zh-Hans":self.assertTrue(CJK.search(values[name]),name)
            quick=read_plist(QUICK/(lang+".lproj")/"Localizable.strings")
            self.assertTrue(errorKeys<=quick.keys())
            for key in errorKeys:
                self.assertTrue(quick[key])
                if lang=="zh-Hans":self.assertTrue(CJK.search(quick[key]),key)

    def test_built_bundles_if_supplied(self):
        if not BUILT:self.skipTest("Pass the Xcode-built .app to check actual bundle resources.")
        for lang in locales():
            app_resource=BUILT/"Contents/Resources"/(lang+".lproj")/"InfoPlist.strings"
            self.assertTrue(app_resource.is_file())
            self.assertEqual(read_plist(app_resource),read_plist(APP/(lang+".lproj")/"InfoPlist.strings"),f"Stale packaged app resource {lang}")
            for name in ["CloudDriveFileProvider","CloudDriveQuickAction"]:
                for filename in ["Localizable.strings","InfoPlist.strings"]:
                    p=BUILT/"Contents/PlugIns"/(name+".appex")/"Contents/Resources"/(lang+".lproj")/filename
                    self.assertTrue(p.is_file(),str(p))
                    source_root=PROVIDER if name=="CloudDriveFileProvider" else QUICK
                    self.assertEqual(read_plist(p),read_plist(source_root/(lang+".lproj")/filename),f"Stale packaged native resource {name}/{lang}/{filename}")
        shared=[]
        for p in BUILT.rglob("*.bundle"):
            candidates=[p/"Contents/Resources/en.lproj/Localizable.strings",p/"en.lproj/Localizable.strings"]
            if any(x.is_file() and "language_system" in read_plist(x) for x in candidates):
                shared.append(p)
        self.assertTrue(shared,"Shared localization resource bundle missing from actual application")
        # Verify every active language and plural dictionary in the actual support bundle.
        bundle_root = shared[0] / "Contents/Resources" if (shared[0] / "Contents/Resources/en.lproj").is_dir() else shared[0]
        for lang in locales():
            for filename in ["Localizable.strings", "Localizable.stringsdict"]:
                packaged = bundle_root / (lang+".lproj") / filename
                self.assertTrue(packaged.is_file(),str(packaged))
                self.assertEqual(read_plist(packaged),read_plist(CATALOGS/(lang+".lproj")/filename),f"Stale built resource {lang}/{filename}")
        # Foundation lookup against the packaged resource bundle, not only source tables.
        compile_swift("""
import Foundation
let catalog = LocalizationCatalog(bundle: Bundle(url: URL(fileURLWithPath: CommandLine.arguments[1]))!)
precondition(catalog.availableLanguages.contains(.english) && catalog.availableLanguages.contains(.chinese))
precondition(catalog.text("cancel",language:.english) == "Cancel")
precondition(catalog.text("cancel",language:.chinese) == "取消")
precondition(catalog.text("language_system",language:.chinese) == "跟随系统")
precondition(catalog.text("cache_pinned_items_unit",language:.english,arguments:[1]) == "1 item")
precondition(catalog.text("cache_pinned_items_unit",language:.english,arguments:[2]) == "2 items")
for language in ["en-US", "en-GB", "zh-CN"] {
    let candidate = AppLanguage(rawValue:language)!
    precondition(catalog.availableLanguages.contains(candidate))
    precondition(catalog.text("language_system",language:candidate) != "language_system")
}
let expected = try JSONDecoder().decode([String:String].self, from: Data(CommandLine.arguments[2].utf8))
let pluralKeys = CommandLine.arguments[3].split(separator: ",").map(String.init)
precondition(Set(catalog.availableLanguages.map(\.rawValue)) == Set(expected.keys), "Built catalog language registration mismatch")
var cases = 0
for (locale, cancelText) in expected {
    let candidate = AppLanguage(rawValue: locale)!
    precondition(catalog.text("cancel", language: candidate) == cancelText, "Real locale lookup mismatch: \(locale)")
    for key in pluralKeys {
        for n in [0,1,2,3,5,11,21,100,101] {
            let rendered = catalog.text(key, language: candidate, arguments: [n])
            precondition(!rendered.isEmpty && rendered != key && !rendered.contains("%#@") && !rendered.contains("%d"), "Unresolved plural: \(locale)/\(key)/\(n): \(rendered)")
            cases += 1
        }
    }
}
let providerRoot = URL(fileURLWithPath: CommandLine.arguments[4])
for locale in expected.keys {
    let native = Bundle(url: providerRoot.appendingPathComponent(locale + ".lproj", isDirectory: true))!
    let lookup: (String) -> String = { native.localizedString(forKey: $0, value: "__MISSING__", table: "Localizable") }
    let message = lookup("quick_sync_toggle_unavailable")
    let ignore = lookup("Ignore Sync")
    let resume = lookup("Resume Sync")
    precondition([message,ignore,resume].allSatisfy { $0 != "__MISSING__" }, "Missing native sync error lookup: \(locale)")
    let formatted = String(format: message, locale: Locale(identifier:locale), arguments: [ignore,resume])
    precondition(formatted.contains(ignore) && formatted.contains(resume) && !formatted.contains("%1$@") && !formatted.contains("%2$@"), "Incorrect menu names in native localized error: \(locale)")
}
print("Actual packaged Foundation lookup for \(expected.count) locales and \(cases) plural renderings succeeded.")
print("Actual native Finder error formatting succeeded for \(expected.count) locales.")
""",[SUPPORT/"LocalizationCatalog.swift"],[shared[0],json.dumps({lang:values['cancel'] for lang,values in tables().items()},ensure_ascii=False),','.join(sorted(read_plist(CATALOGS/'en.lproj'/'Localizable.stringsdict'))), BUILT/"Contents/PlugIns/CloudDriveFileProvider.appex/Contents/Resources"])

BUILT=Path(sys.argv.pop(1)).resolve() if len(sys.argv)>1 and sys.argv[1].endswith(".app") else None
if __name__=="__main__": unittest.main(verbosity=2)
