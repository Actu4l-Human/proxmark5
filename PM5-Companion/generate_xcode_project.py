#!/usr/bin/env python3
"""Generate a small, deterministic, dependency-free Xcode project for PM5 Companion.
The generated project is included in the release archive, so users don't need XcodeGen.
"""
from pathlib import Path
import argparse
import hashlib
import json
import re
import subprocess
import sys

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--check', action='store_true', help='Fail if the checked-in project is stale; do not modify it.')
args = parser.parse_args()
root=Path(__file__).resolve().parent
out = root / 'Proxmark5.xcodeproj' / 'project.pbxproj'

try:
    version = json.loads((root / 'version.json').read_text())
    if not (re.fullmatch(r'\d+\.\d+\.\d+', version['marketing']) and re.fullmatch(r'\d+', version['build'])):
        raise ValueError
except (OSError, ValueError, KeyError, TypeError):
    sys.exit('version.json is missing or invalid; no files changed.')

def parse_project(content):
    """Use Apple's OpenStep parser; never guess signing from project text."""
    try:
        result = subprocess.run(['plutil', '-convert', 'json', '-o', '-', '--', '-'],
                                input=content, text=True, capture_output=True, check=True)
        data = json.loads(result.stdout)
        if not isinstance(data.get('objects'), dict):
            raise ValueError('missing project objects')
        return data
    except (OSError, subprocess.CalledProcessError, ValueError, AttributeError) as error:
        sys.exit(f'Cannot parse Xcode project; no files changed: {error}')

def configurations(data, owner_type, target_name="Proxmark5"):
    try:
        objects = data['objects']
        targets = [item for item in objects.values()
                   if item.get('isa') == owner_type and (owner_type == 'PBXProject' or item.get('name') == target_name)]
        if len(targets) != 1:
            raise ValueError(f'expected exactly one {owner_type}')
        configs = objects[targets[0]['buildConfigurationList']]['buildConfigurations']
        result = {}
        for identifier in configs:
            config = objects[identifier]
            if 'baseConfigurationReference' in config:
                raise ValueError('xcconfig base configurations are unsupported; preserve them with Xcode or XcodeGen')
            name = config['name']
            settings = config['buildSettings']
            if name in result or not isinstance(settings, dict):
                raise ValueError('invalid or duplicate target configuration')
            result[name] = settings
        if set(result) != {'Debug', 'Release'}:
            raise ValueError('expected Debug and Release target configurations')
        return result
    except (KeyError, TypeError, AttributeError, ValueError) as error:
        sys.exit(f'Cannot read signing settings; no files changed: {error}')

def signing_key(key):
    base = key.split('[', 1)[0]
    return (base in {'DEVELOPMENT_TEAM', 'PRODUCT_BUNDLE_IDENTIFIER', 'PROVISIONING_PROFILE',
                     'PROVISIONING_PROFILE_SPECIFIER', 'OTHER_CODE_SIGN_FLAGS'}
            or base.startswith('CODE_SIGN'))

def pbx_value(value):
    if isinstance(value, str):
        return json.dumps(value, ensure_ascii=True)
    if isinstance(value, list):
        return '(' + ''.join(pbx_value(item) + ',' for item in value) + ')'
    sys.exit('Unsupported signing setting value; no files changed.')

existing = parse_project(out.read_text()) if out.exists() else None
def preserved_signing(owner_type, target_name="Proxmark5"):
    return ({name: {key: value for key, value in settings.items() if signing_key(key)}
             for name, settings in configurations(existing, owner_type, target_name).items()}
            if existing is not None else {})

local_signing = preserved_signing('PBXNativeTarget')
project_signing = preserved_signing('PBXProject')

folders = ('Core', 'Bluetooth', 'Models', 'Views')
paths = sorted(str(path.relative_to(root)) for path in (root/'Proxmark5/Sources').rglob('*.swift'))
# UI automation is an executable iOS bundle; app tests link the app module and run inside the app process.
test_targets = [{'key': 'test', 'name': 'PM5UITests', 'group': 'UI Tests', 'phase': 'UI Test Sources', 'configs': 'UI test configurations', 'product_type': 'com.apple.product-type.bundle.ui-testing', 'bundle': 'com.example.PM5Companion.UITests', 'settings': {'TEST_TARGET_NAME': 'Proxmark5'}},
                {'key': 'apptest', 'name': 'PM5AppTests', 'group': 'App Tests', 'phase': 'App Test Sources', 'configs': 'App test configurations', 'product_type': 'com.apple.product-type.bundle.unit-test', 'bundle': 'com.example.PM5Companion.AppTests', 'settings': {'TEST_HOST': '"$(BUILT_PRODUCTS_DIR)/Proxmark5.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/Proxmark5"', 'BUNDLE_LOADER': '"$(TEST_HOST)"'}}]
for t in test_targets:
    t['paths'] = sorted(str(path.relative_to(root)) for path in (root/'Tests'/t['name']).rglob('*.swift'))
    for path in t['paths']:
        if len(Path(path).parts) != 3:
            sys.exit(f'Unsupported {t["name"]} source directory; update the generator: {path}')
    t['exists'] = existing is not None and any(o.get('isa') == 'PBXNativeTarget' and o.get('name') == t['name'] for o in existing['objects'].values())
    t['signing'] = preserved_signing('PBXNativeTarget', t['name']) if t['exists'] else {}
test_paths = [path for t in test_targets for path in t['paths']]
if not paths:
    sys.exit('No Swift application sources found.')
for path in paths:
    # The navigator below mirrors these one-level source directories.
    parts = Path(path).parts
    if len(parts) != 4 or parts[2] not in folders:
        sys.exit(f'Unsupported source directory; update the generator: {path}')
asset='Proxmark5/Resources/Assets.xcassets'
plist='Proxmark5/Resources/Info.plist'
privacy='Proxmark5/Resources/PrivacyInfo.xcprivacy'
def uid(name): return hashlib.sha256(('PM5App-'+name).encode()).hexdigest().upper()[:24]
project=uid('project'); target=uid('target'); main=uid('group-main'); sources=uid('sources-group'); resources=uid('resources-group'); products=uid('products-group'); app=uid('product-app'); phase_sources=uid('phase-sources'); phase_resources=uid('phase-resources'); phase_frameworks=uid('phase-frameworks'); pcfg=uid('pcfg'); tcfg=uid('tcfg'); dbg=uid('debug-project'); rel=uid('release-project'); td=uid('debug-target'); tr=uid('release-target')
fileid=lambda p:uid('file-'+p)
buildid=lambda p:uid('build-'+p)
lines=['// !$*UTF8*$!', '{', '  archiveVersion = 1;', '  classes = {};', '  objectVersion = 56;', '  objects = {']
def obj(i, name, fields):
    lines.append(f'    {i} /* {name} */ = {{')
    lines.extend('      '+line for line in fields)
    lines.append('    };')
for p in paths+test_paths+[asset, privacy]:
    if p.endswith('.swift'):
        obj(buildid(p),Path(p).name+' in Sources',['isa = PBXBuildFile;',f'fileRef = {fileid(p)} /* {Path(p).name} */;'])
        mode='sourcecode.swift'
    else:
        obj(buildid(p),Path(p).name+' in Resources',['isa = PBXBuildFile;',f'fileRef = {fileid(p)} /* {Path(p).name} */;'])
        mode='text.xml' if p == privacy else 'folder.assetcatalog'
    filename = Path(p).name
    path_value = filename if re.fullmatch(r'[A-Za-z0-9_.-]+', filename) else pbx_value(filename)
    obj(fileid(p),filename,['isa = PBXFileReference;',f'lastKnownFileType = {mode};',f'path = {path_value};','sourceTree = "<group>";'])
obj(fileid(plist),'Info.plist',['isa = PBXFileReference;','lastKnownFileType = text.plist.xml;','path = Info.plist;','sourceTree = "<group>";'])
obj(app,'Proxmark5.app',['isa = PBXFileReference;', 'explicitFileType = wrapper.application;', 'includeInIndex = 0;', 'path = Proxmark5.app;', 'sourceTree = BUILT_PRODUCTS_DIR;'])
obj(phase_sources,'Sources', ['isa = PBXSourcesBuildPhase;', 'buildActionMask = 2147483647;', 'files = (']+[f'{buildid(p)} /* {Path(p).name} in Sources */,' for p in paths]+[');','runOnlyForDeploymentPostprocessing = 0;'])
obj(phase_resources,'Resources',['isa = PBXResourcesBuildPhase;','buildActionMask = 2147483647;',f'files = ({buildid(asset)} /* Assets.xcassets in Resources */, {buildid(privacy)} /* PrivacyInfo.xcprivacy in Resources */,);','runOnlyForDeploymentPostprocessing = 0;'])
obj(phase_frameworks,'Frameworks',['isa = PBXFrameworksBuildPhase;', 'buildActionMask = 2147483647;', 'files = ();','runOnlyForDeploymentPostprocessing = 0;'])
obj(main,'Main group',['isa = PBXGroup;',f'children = ({sources} /* Sources */, {resources} /* Resources */, {products} /* Products */, ' + ''.join(f'{uid(t["key"]+"-group")} /* {t["group"]} */,' for t in test_targets) + ');','sourceTree = "<group>";'])
# Groups reference nested files relative to Sources, so ensure actual paths under that group.
# Keep physical folder structure simple with groups matching directory hierarchy.
subgroups=[]
for folder in folders:
    g=uid('group-'+folder); subgroups.append((folder,g))
    content=[p for p in paths if '/'+folder+'/' in p]
    obj(g,folder,['isa = PBXGroup;', 'children = (']+[f'{fileid(p)} /* {Path(p).name} */,' for p in content]+[');',f'path = {folder};','sourceTree = "<group>";'])
obj(sources,'Sources',['isa = PBXGroup;', 'children = (']+[f'{g} /* {f} */,' for f,g in subgroups]+[');','path = Proxmark5/Sources;','sourceTree = "<group>";'])
obj(resources,'Resources',['isa = PBXGroup;',f'children = ({fileid(asset)} /* Assets.xcassets */, {fileid(privacy)} /* PrivacyInfo.xcprivacy */, {fileid(plist)} /* Info.plist */,);','path = Proxmark5/Resources;','sourceTree = "<group>";'])
obj(products,'Products',['isa = PBXGroup;',f'children = ({app} /* Proxmark5.app */, ' + ''.join(f'{uid(t["key"]+"-product")} /* {t["name"]}.xctest */,' for t in test_targets) + ');','name = Products;','sourceTree = "<group>";'])
obj(target,'Proxmark5',['isa = PBXNativeTarget;',f'buildConfigurationList = {tcfg} /* Build configuration list for PBXNativeTarget "Proxmark5" */;', f'buildPhases = ({phase_sources} /* Sources */, {phase_resources} /* Resources */, {phase_frameworks} /* Frameworks */,);', 'buildRules = ();', 'dependencies = ();', 'name = Proxmark5;',f'productReference = {app} /* Proxmark5.app */;', 'productName = Proxmark5;', 'productType = "com.apple.product-type.application";'])
obj(project,'Project',['isa = PBXProject;', 'attributes = { BuildIndependentTargetsInParallel = YES; LastUpgradeCheck = 1600; TargetAttributes = { '+target+' = { CreatedOnToolsVersion = 16.0; }; }; };',f'buildConfigurationList = {pcfg} /* Build configuration list for PBXProject */;', 'compatibilityVersion = "Xcode 14.0";', 'developmentRegion = en;', 'hasScannedForEncodings = 0;',f'mainGroup = {main};',f'productRefGroup = {products} /* Products */;', 'projectDirPath = "";', 'projectRoot = "";', f'targets = ({target} /* Proxmark5 */, ' + ''.join(f'{uid(t["key"]+"-target")} /* {t["name"]} */,' for t in test_targets) + ');'])
commonProj={'CLANG_ENABLE_MODULES':'YES','CLANG_ENABLE_OBJC_ARC':'YES','SDKROOT':'iphoneos','IPHONEOS_DEPLOYMENT_TARGET':'17.0','SWIFT_VERSION':'5.0','TARGETED_DEVICE_FAMILY':'1','SUPPORTED_PLATFORMS':'"iphoneos iphonesimulator"'}
commonTarget={'ASSETCATALOG_COMPILER_APPICON_NAME':'AppIcon','ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME':'AccentColor','CODE_SIGN_STYLE':'Automatic','CURRENT_PROJECT_VERSION':version['build'],'GENERATE_INFOPLIST_FILE':'NO','INFOPLIST_FILE':'Proxmark5/Resources/Info.plist','IPHONEOS_DEPLOYMENT_TARGET':'17.0','MARKETING_VERSION':version['marketing'],'PRODUCT_BUNDLE_IDENTIFIER':'com.example.PM5Companion','PRODUCT_NAME':'"$(TARGET_NAME)"','SWIFT_VERSION':'5.0','SWIFT_EMIT_LOC_STRINGS':'YES','TARGETED_DEVICE_FAMILY':'1','SUPPORTS_MACCATALYST':'NO','DEVELOPMENT_TEAM':'""'}
commonTarget['CODE_SIGN_ENTITLEMENTS'] = 'Proxmark5/Proxmark5.entitlements'
def cfg(id,name,settings):
    fields=['isa = XCBuildConfiguration;', 'buildSettings = {']+[f'  {k} = {v};' for k,v in settings.items()]+['};',f'name = {name};']
    obj(id,name,fields)
def signed_settings(settings, name, preserved):
    # Missing target keys must remain missing so project-level inheritance works.
    if existing is not None:
        settings = {key: value for key, value in settings.items() if not signing_key(key)}
    for key, value in preserved.get(name, {}).items():
        settings[json.dumps(key)] = pbx_value(value)
    return settings

cfg(dbg,'Debug',signed_settings(commonProj|{'DEBUG_INFORMATION_FORMAT':'dwarf','ENABLE_TESTABILITY':'YES','GCC_OPTIMIZATION_LEVEL':'0','SWIFT_OPTIMIZATION_LEVEL':'"-Onone"','ONLY_ACTIVE_ARCH':'YES'}, 'Debug', project_signing))
cfg(rel,'Release',signed_settings(commonProj|{'DEBUG_INFORMATION_FORMAT':'"dwarf-with-dsym"','SWIFT_COMPILATION_MODE':'wholemodule','SWIFT_OPTIMIZATION_LEVEL':'"-O"'}, 'Release', project_signing))

def target_settings(name, extra=None):
    return signed_settings(commonTarget | (extra or {}), name, local_signing)

cfg(td,'Debug',target_settings('Debug', {'SWIFT_ACTIVE_COMPILATION_CONDITIONS':'DEBUG','GCC_PREPROCESSOR_DEFINITIONS':'"DEBUG=1"'}))
cfg(tr,'Release',target_settings('Release'))
obj(pcfg,'Build configuration list for PBXProject',['isa = XCConfigurationList;',f'buildConfigurations = ({dbg} /* Debug */, {rel} /* Release */,);','defaultConfigurationIsVisible = 0;','defaultConfigurationName = Release;'])
obj(tcfg,'Build configuration list for PBXNativeTarget',['isa = XCConfigurationList;',f'buildConfigurations = ({td} /* Debug */, {tr} /* Release */,);','defaultConfigurationIsVisible = 0;','defaultConfigurationName = Release;'])
# UI automation is an executable iOS bundle with a dependency on the real app; app tests link the app module and run inside the app process.
for t in test_targets:
    key=t['key']; name=t['name']
    obj(uid(key+'-group'),t['group'],['isa = PBXGroup;', 'children = (' + ','.join(fileid(p) for p in t['paths']) + ',);' if t['paths'] else 'children = ();', f'path = Tests/{name};', 'sourceTree = "<group>";'])
    obj(uid(key+'-product'),name+'.xctest',['isa = PBXFileReference;', 'explicitFileType = wrapper.cfbundle;', 'includeInIndex = 0;', f'path = {name}.xctest;', 'sourceTree = BUILT_PRODUCTS_DIR;'])
    obj(uid(key+'-sources'),t['phase'],['isa = PBXSourcesBuildPhase;', 'buildActionMask = 2147483647;', 'files = (' + ','.join(buildid(p) for p in t['paths']) + ',);' if t['paths'] else 'files = ();', 'runOnlyForDeploymentPostprocessing = 0;'])
    obj(uid(key+'-proxy'),'App proxy',['isa = PBXContainerItemProxy;', f'containerPortal = {project};', 'proxyType = 1;', f'remoteGlobalIDString = {target};', 'remoteInfo = Proxmark5;'])
    obj(uid(key+'-dependency'),'App dependency',['isa = PBXTargetDependency;', f'target = {target};', f'targetProxy = {uid(key+"-proxy")};'])
    obj(uid(key+'-target'),name,['isa = PBXNativeTarget;', f'buildConfigurationList = {uid(key+"-configs")};', f'buildPhases = ({uid(key+"-sources")},);', 'buildRules = ();', f'dependencies = ({uid(key+"-dependency")},);', f'name = {name};', f'productName = {name};', f'productReference = {uid(key+"-product")};', f'productType = "{t["product_type"]}";'])
    for config in ('Debug', 'Release'):
        test_settings = {'PRODUCT_BUNDLE_IDENTIFIER': t['bundle'], 'PRODUCT_NAME': '"$(TARGET_NAME)"', 'GENERATE_INFOPLIST_FILE': 'YES', **t['settings'], 'CODE_SIGN_STYLE': 'Automatic', 'SWIFT_VERSION': '5.0'}
        if t['exists']:
            test_settings = signed_settings(test_settings, config, t['signing'])
        cfg(uid(key+'-'+config), config, test_settings)
    obj(uid(key+'-configs'),t['configs'],['isa = XCConfigurationList;', f'buildConfigurations = ({uid(key+"-Debug")},{uid(key+"-Release")},);', 'defaultConfigurationIsVisible = 0;', 'defaultConfigurationName = Release;'])
lines+=['  };',f'  rootObject = {project} /* Project */;', '}']
content = '\n'.join(lines)+'\n'
generated = parse_project(content)
import xml.etree.ElementTree as ET
scheme_path = root / 'Proxmark5.xcodeproj/xcshareddata/xcschemes/Proxmark5.xcscheme'
if scheme_path.exists():
    scheme = ET.parse(scheme_path)
    testables = scheme.find('.//Testables')
    if testables is None:
        sys.exit('Scheme is missing Testables; no files changed.')
    missing = [t for t in test_targets if testables.find(".//BuildableReference[@BlueprintIdentifier='" + uid(t['key']+'-target') + "']") is None]
    if missing:
        if args.check:
            sys.exit(f'Scheme is missing the {missing[0]["name"]} target. Regenerate the project.')
        for t in missing:
            testable = ET.SubElement(testables, 'TestableReference', {'skipped': 'NO'})
            ET.SubElement(testable, 'BuildableReference', {'BuildableIdentifier': 'primary', 'BlueprintIdentifier': uid(t['key']+'-target'), 'BuildableName': t['name'] + '.xctest', 'BlueprintName': t['name'], 'ReferencedContainer': 'container:Proxmark5.xcodeproj'})
        ET.indent(scheme, space='   ')
        scheme.write(scheme_path, encoding='UTF-8', xml_declaration=True)

if args.check:
    if existing is None or existing != generated:
        sys.exit('Xcode project is stale. Run: python3 generate_xcode_project.py')
    print(f'Xcode project matches {len(paths)} application, {len(test_targets[0]["paths"])} UI test and {len(test_targets[1]["paths"])} app test Swift sources.')
else:
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(content)
    print(out,'lines',len(lines))
