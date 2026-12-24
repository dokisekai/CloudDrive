#!/usr/bin/env python3
"""Scaffold an isolated localization draft or import a reviewed candidate."""
from pathlib import Path
from collections import Counter
import argparse
import hashlib
import json
import plistlib
import re
import shutil
import subprocess

ROOT=Path(__file__).resolve().parents[1]
SUPPORT=ROOT/"Sources/CloudDriveSupport/Localization"
APP=ROOT/"Sources/CloudDrive"
PROVIDER=ROOT/"Sources/CloudDriveFileProvider"
QUICK=ROOT/"Sources/CloudDriveQuickAction"
PROJECT=ROOT/"CloudDrive.xcodeproj/project.pbxproj"
PLAN=ROOT/"docs/development/localization-plan.json"
DRAFTS=ROOT/".build/l10n-drafts"
FORMAT=re.compile(r'%(?!%)(?:\d+\$)?(?:[-+0#]*\d*(?:\.\d+)?)?(?:ll|l|z)?[@diufFeEgGxXosc]')

def language_id(value):
    if not re.fullmatch(r"[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*",value):
        raise argparse.ArgumentTypeError("Use BCP-47, e.g. ja, fr, de or zh-Hant.")
    parts=value.split("-")
    return "-".join([parts[0].lower(),*[part.title() if len(part)==4 else part.upper() if len(part)==2 else part for part in parts[1:]]])

def file_specs(lang):
    for root,role,names in [(SUPPORT,"shared",["Localizable.strings","Localizable.stringsdict"]),
                             (APP,"app",["InfoPlist.strings"]),
                             (PROVIDER,"provider",["InfoPlist.strings","Localizable.strings"]),
                             (QUICK,"quick",["InfoPlist.strings","Localizable.strings"])]:
        for name in names:
            yield root/"en.lproj"/name,DRAFTS/lang/role/name,root/(lang+".lproj")/name

def read_plist(path):
    return plistlib.loads(subprocess.check_output(["/usr/bin/plutil","-convert","xml1","-o","-",str(path)]))
def formats(value):
    return Counter(FORMAT.findall(value.replace("%%"," ")))

def validate_draft(lang, specs):
    review_path=DRAFTS/lang/"review.json"
    if not review_path.is_file():raise ValueError("review.json is required; do not import a template as translated.")
    review=json.loads(review_path.read_text())
    if review.get("locale")!=lang or review.get("approved_for_candidate") is not True:
        raise ValueError("The locale must have explicit candidate review approval.")
    for field in ["translation_review","security_review","identical_strings_review"]:
        if not isinstance(review.get(field),str) or not review[field].strip():
            raise ValueError(f"Missing meaningful {field} evidence.")
    planned=next((item for item in json.loads(PLAN.read_text())["locales"] if item["locale"]==lang),None)
    categories=set(planned["cardinalPluralCategories"] if planned else review.get("cldr_cardinal_categories",[]))
    if "other" not in categories:raise ValueError("CLDR cardinal plural categories must include other.")
    for english,draft,_ in specs:
        if not draft.is_file():raise ValueError(f"Missing draft file {draft.relative_to(ROOT)}")
        reference=read_plist(english);translated=read_plist(draft)
        if set(reference)!=set(translated):
            raise ValueError(f"{draft.name} incomplete: missing {len(set(reference)-set(translated))}, extra {len(set(translated)-set(reference))}")
        if draft.suffix==".stringsdict":
            for key,source in reference.items():
                target=translated[key];var=target.get("count",{})
                if target.get("NSStringLocalizedFormatKey")!=source["NSStringLocalizedFormatKey"] or var.get("NSStringFormatSpecTypeKey")!="NSStringPluralRuleType" or var.get("NSStringFormatValueTypeKey")!="d":
                    raise ValueError(f"{key}: plural variable or argument schema changed")
                supplied=set(var)-{"NSStringFormatSpecTypeKey","NSStringFormatValueTypeKey"}
                if not categories<=supplied:
                    raise ValueError(f"{key}: missing plural categories {sorted(categories-supplied)}")
                for cat in categories:
                    if not isinstance(var[cat],str) or not var[cat].strip() or any(token!="%d" for token in formats(var[cat])):
                        raise ValueError(f"{key}/{cat}: invalid plural translation")
        else:
            for key,value in reference.items():
                translatedValue=translated[key]
                if not isinstance(translatedValue,str) or not translatedValue.strip():
                    raise ValueError(f"{key}: empty translation")
                if formats(value)!=formats(translatedValue):
                    raise ValueError(f"{key}: format placeholders changed")
            if draft.parent.name=="shared" and not lang.startswith("en") and all(translated[k]==reference[k] for k in reference):
                raise ValueError("An unchanged English template is not a translation.")
    return review

def register_xcode(project,lang):
    region=re.search(r'knownRegions = \(\s*(.*?)\n\s*\);',project,re.S)
    if not region:raise ValueError("Could not locate Xcode knownRegions")
    if not re.search(r'(?<![\w-])"?'+re.escape(lang)+r'"?\s*,',region.group(1)):
        project=project[:region.end(1)]+'\n\t\t\t\t"'+lang+'",'+project[region.end(1):]
    refs=[]
    for name,group in [("InfoPlist.strings","CD2600000000000000000002"),("Localizable.strings","CD2600000000000000000006")]:
        oid=hashlib.sha256(("CloudDrive/QuickAction/"+lang+"/"+name).encode()).hexdigest()[:24].upper()
        if oid in project:raise ValueError("Unexpected Xcode reference collision")
        refs.append(f'\t\t{oid} /* {lang} */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.strings; name = "{lang}"; path = "Sources/CloudDriveQuickAction/{lang}.lproj/{name}"; sourceTree = SOURCE_ROOT; }};')
        pattern=r'('+group+r'\s*/\* '+re.escape(name)+r' \*/\s*=\s*\{\s*isa\s*=\s*PBXVariantGroup;\s*children\s*=\s*\()([^)]*)(\);)'
        project,count=re.subn(pattern,lambda m:m.group(1)+m.group(2)+oid+", "+m.group(3),project)
        if count!=1:raise ValueError(f"Missing Quick Action localization group: {name}")
    return project.replace("/* Begin PBXFileReference section */","/* Begin PBXFileReference section */\n"+"\n".join(refs),1)

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("language",type=language_id)
    parser.add_argument("--dry-run",action="store_true")
    parser.add_argument("--import-reviewed",action="store_true",help="Import a reviewed complete draft into candidate source; never publish automatically.")
    args=parser.parse_args();lang=args.language
    specs=list(file_specs(lang))
    for source,_,dest in specs:
        if not source.is_file():parser.error(f"Missing English template: {source.relative_to(ROOT)}")
        if dest.exists():parser.error(f"Language already registered: {dest.relative_to(ROOT)}")
    if not args.import_reviewed:
        for source,draft,_ in specs:
            print(("Would scaffold " if args.dry_run else "Scaffold ")+str(draft.relative_to(ROOT)))
            if not args.dry_run and not draft.exists():
                draft.parent.mkdir(parents=True,exist_ok=True)
                shutil.copy2(source,draft)
        print("Draft only: no production resources or project registration. Translate and record review.json before importing.")
        return
    try:
        review=validate_draft(lang,specs)
        project=register_xcode(PROJECT.read_text(),lang)
    except (ValueError,subprocess.CalledProcessError) as exc:parser.error(str(exc))
    for _,_,dest in specs:print(("Would import " if args.dry_run else "Import ")+str(dest.relative_to(ROOT)))
    if args.dry_run:return
    for _,draft,dest in specs:
        dest.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(draft,dest)
    PROJECT.write_text(project)
    # Review evidence remains separate from runtime resources.
    reviewPath=ROOT/"docs/development/localization-reviews"/(lang+".json")
    reviewPath.parent.mkdir(parents=True,exist_ok=True)
    reviewPath.write_text(json.dumps(review,ensure_ascii=False,indent=2)+"\n")
    # Native system resources are copied by Xcode, not by the SwiftPM-only test harness.
    p=ROOT/"Package.swift";s=p.read_text()
    s=s.replace('"en.lproj", "zh-Hans.lproj"','"en.lproj", "zh-Hans.lproj", "'+lang+'.lproj"') if '"'+lang+'.lproj"' not in s else s
    p.write_text(s)
    print("Reviewed candidate imported; perform real app/Finder UI checks before publishing. No automatic publish.")

if __name__=="__main__":main()
