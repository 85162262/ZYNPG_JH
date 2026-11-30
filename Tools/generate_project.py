#!/usr/bin/env python3
"""Generate a dependency-free Xcode project for ZYNPG_JH."""
import hashlib
import json
import os
import pathlib
import plistlib
import shutil
import subprocess

root = pathlib.Path(__file__).resolve().parents[1]
project = root / 'ZYNPG_JH.xcodeproj'
project.mkdir(exist_ok=True)

# Keep local signing choices when regenerating an existing project on macOS.
local_settings = {}
existing = project / 'project.pbxproj'
if existing.exists() and shutil.which('plutil'):
    converted = subprocess.run(['plutil', '-convert', 'xml1', '-o', '-', str(existing)],
                               check=True, capture_output=True)
    previous = plistlib.loads(converted.stdout)['objects']
    for item in previous.values():
        if item.get('isa') == 'PBXNativeTarget' and item.get('name') == 'ZYNPG_JH':
            configs = previous[item['buildConfigurationList']]['buildConfigurations']
            local_settings = {previous[key]['name']: previous[key]['buildSettings'] for key in configs}
            break


def uid(name):
    return hashlib.sha1(name.encode()).hexdigest()[:24].upper()


def q(value):
    return json.dumps(str(value))


objects = []


def add(key, value):
    objects.append(f'{uid(key)} = {{ {value} }};')
    return uid(key)


sources = sorted([
    *root.glob('App/*.swift'),
    *root.glob('App/*.m'),
    *root.rglob('Sources/TDSCarKitCore/**/*.swift'),
    *root.glob('Sources/CTDSCarKitCrypto/*.c')
], key=lambda p: p.relative_to(root).as_posix())

refs = []
builds = []
for path in sources:
    relative = path.relative_to(root).as_posix()
    filetype = {'.c': 'sourcecode.c.c', '.m': 'sourcecode.c.objc', '.swift': 'sourcecode.swift'}[path.suffix]
    ref = add('ref:' + relative, f'isa = PBXFileReference; lastKnownFileType = {filetype}; path = {q(relative)}; sourceTree = "<group>";')
    refs.append(ref)
    builds.append(add('build:' + relative, f'isa = PBXBuildFile; fileRef = {ref};'))

assets = add('assets', 'isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = App/Assets.xcassets; sourceTree = "<group>";')
refs.append(assets)
asset_resource = add('assets-build', f'isa = PBXBuildFile; fileRef = {assets};')
resource_builds = [asset_resource]

# Bundle any staged MFi identity files at the app bundle root so the app can load them directly.
identity_exts = {'.p7b', '.pk8', '.cer', '.der', '.x963'}
bundled_identity_files = sorted({
    *(p for p in root.glob('App/authentication/*') if p.is_file() and p.suffix.lower() in identity_exts),
    *(p for p in root.glob('App/BundledIdentity/*') if p.is_file() and not p.name.startswith('.')),
}, key=lambda p: p.relative_to(root).as_posix())
for path in bundled_identity_files:
    relative = path.relative_to(root).as_posix()
    ref = add('ref:' + relative, f'isa = PBXFileReference; lastKnownFileType = file; path = {q(relative)}; sourceTree = "<group>";')
    refs.append(ref)
    resource_builds.append(add('build:' + relative, f'isa = PBXBuildFile; fileRef = {ref};'))

resources_dir = root / 'App/Resources'
bundled_resource_files = sorted(
    (p for p in resources_dir.rglob('*') if p.is_file() and not p.name.startswith('.')),
    key=lambda p: p.relative_to(root).as_posix(),
) if resources_dir.is_dir() else []
for path in bundled_resource_files:
    relative = path.relative_to(root).as_posix()
    ref = add('ref:' + relative, f'isa = PBXFileReference; lastKnownFileType = file; path = {q(relative)}; sourceTree = "<group>";')
    refs.append(ref)
    resource_builds.append(add('build:' + relative, f'isa = PBXBuildFile; fileRef = {ref};'))

product = add('product', 'isa = PBXFileReference; explicitFileType = wrapper.application; path = ZYNPG_JH.app; sourceTree = BUILT_PRODUCTS_DIR;')
products = add('products', f'isa = PBXGroup; name = Products; children = ({product},); sourceTree = "<group>";')
add('group', f'isa = PBXGroup; children = ({",".join(refs + [products])},); sourceTree = "<group>";')
add('sources', f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(builds)},); runOnlyForDeploymentPostprocessing = 0;')
add('resources', f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(resource_builds)},); runOnlyForDeploymentPostprocessing = 0;')
add('frameworks', 'isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;')

common = {
    'PRODUCT_NAME': 'ZYNPG_JH',
    'PRODUCT_BUNDLE_IDENTIFIER': 'local.zynpg.jh',
    'DEVELOPMENT_TEAM': '',
    'SWIFT_VERSION': '5.0',
    'IPHONEOS_DEPLOYMENT_TARGET': '16.0',
    'TARGETED_DEVICE_FAMILY': '1,2',
    'SDKROOT': 'iphoneos',
    'SUPPORTED_PLATFORMS': 'iphoneos iphonesimulator',
    'SUPPORTS_MACCATALYST': 'NO',
    'SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD': 'NO',
    'INFOPLIST_FILE': 'App/Info.plist',
    'GENERATE_INFOPLIST_FILE': 'NO',
    'MARKETING_VERSION': '1.0.0',
    'CURRENT_PROJECT_VERSION': '1',
    'ZYNPG_BUILD_TIMESTAMP': '',
    'ASSETCATALOG_COMPILER_APPICON_NAME': 'AppIcon',
    'CODE_SIGN_STYLE': 'Automatic',
    'CODE_SIGN_ENTITLEMENTS': '$(ZYNPG_WIFI_ENTITLEMENTS)',
    'TDS_WIFI_NAME_DETECTION': 'NO',
    'SWIFT_OBJC_BRIDGING_HEADER': 'App/ZYNPG_JH-Bridging-Header.h',
    'HEADER_SEARCH_PATHS': '$(SRCROOT)/Sources/CTDSCarKitCrypto/include',
    'CLANG_ENABLE_MODULES': 'YES',
    'CLANG_ENABLE_OBJC_ARC': 'YES',
    'ENABLE_DEBUG_DYLIB': 'NO',
    'ENABLE_USER_SCRIPT_SANDBOXING': 'YES',
    'LD_RUNPATH_SEARCH_PATHS': '$(inherited) @executable_path/Frameworks',
}

project_common = {
    'CLANG_ENABLE_MODULES': 'YES',
    'IPHONEOS_DEPLOYMENT_TARGET': '16.0',
    'SDKROOT': 'iphoneos',
}

for scope in ['project', 'target']:
    configs = []
    for name in ['Debug', 'Release']:
        settings = dict(common) if scope == 'target' else dict(project_common)
        if scope == 'target':
            for key, environment in [('PRODUCT_BUNDLE_IDENTIFIER', 'ZYNPG_BUNDLE_IDENTIFIER'),
                                     ('DEVELOPMENT_TEAM', 'ZYNPG_DEVELOPMENT_TEAM')]:
                value = os.environ.get(environment, local_settings.get(name, {}).get(key, settings.get(key)))
                if value is not None:
                    settings[key] = value
            # 红果核心以 C 静态库形式放进 Frameworks/（scripts/build_ios_core.sh 产出）。
            # 没有这个库时工程照常可编：Swift 侧用 dlsym 解析符号，市场会显示“核心未安装”。
            #
            # 两个参数缺一不可：
            # - -force_load 让归档里的目标文件真的被装进主二进制（dlsym 不产生链接期引用）；
            # - -u _HongguoCoreXXX 把导出符号标记为“必须保留”，否则链接器的 dead-strip
            #   会把没人引用的符号剥掉，运行时 dlsym 依然返回 nil（这个坑极难看出）。
            # 远端构建的工具链目录里可能没有 .a（Windows 侧生成工程时还没有），
            # 因此用 ZYNPG_HONGGUO_CORE=1 可以强制写入链接参数，由远程构建补库。
            has_core = (root / 'Frameworks/HongguoCore.a').exists() or os.environ.get('ZYNPG_HONGGUO_CORE') == '1'
            if has_core:
                core_symbols = ' '.join(f'-Wl,-u,_{name}' for name in
                                        ('HongguoCoreStart', 'HongguoCoreStop', 'HongguoCorePort', 'HongguoCoreHealth'))
                settings['HEADER_SEARCH_PATHS'] = '$(SRCROOT)/Sources/CTDSCarKitCrypto/include $(SRCROOT)/Frameworks'
                settings['OTHER_LDFLAGS'] = (f'-Wl,-force_load,$(SRCROOT)/Frameworks/HongguoCore.a '
                                             f'{core_symbols} -lresolv')
        if scope == 'target':
            settings.update({
                'SWIFT_OPTIMIZATION_LEVEL': '-O',
                'DEBUG_INFORMATION_FORMAT': 'dwarf',
                'SWIFT_ACTIVE_COMPILATION_CONDITIONS': 'DEBUG' if name == 'Debug' else ''
            })
        configs.append(add(scope + name, 'isa = XCBuildConfiguration; name = ' + name + '; buildSettings = {' + ' '.join(f'{k} = {q(v)};' for k, v in settings.items()) + '};'))
    add(scope + 'configs', f'isa = XCConfigurationList; buildConfigurations = ({",".join(configs)},); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')

target_id = add('target', f'isa = PBXNativeTarget; name = ZYNPG_JH; productName = ZYNPG_JH; productReference = {product}; productType = "com.apple.product-type.application"; buildConfigurationList = {uid("targetconfigs")}; buildPhases = ({uid("sources")},{uid("frameworks")},{uid("resources")},); buildRules = (); dependencies = ();')
team_for_attrs = os.environ.get('ZYNPG_DEVELOPMENT_TEAM', local_settings.get('Release', {}).get('DEVELOPMENT_TEAM', common['DEVELOPMENT_TEAM']))
add('project', f'isa = PBXProject; attributes = {{ LastUpgradeCheck = 1600; TargetAttributes = {{ {target_id} = {{ DevelopmentTeam = {q(team_for_attrs)}; ProvisioningStyle = Automatic; }}; }}; }}; buildConfigurationList = {uid("projectconfigs")}; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; knownRegions = (en, Base); mainGroup = {uid("group")}; productRefGroup = {products}; projectDirPath = ""; projectRoot = ""; targets = ({target_id},);')

(project / 'project.pbxproj').write_text(
    '// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n' +
    '\n'.join(objects) +
    f'\n}}; rootObject = {uid("project")}; }}\n',
    encoding='utf-8'
)

schemes = project / 'xcshareddata/xcschemes'
schemes.mkdir(parents=True, exist_ok=True)
reference = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid("target")}" BuildableName="ZYNPG_JH.app" BlueprintName="ZYNPG_JH" ReferencedContainer="container:ZYNPG_JH.xcodeproj"/>'
(schemes / 'ZYNPG_JH.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{reference}</BuildActionEntry></BuildActionEntries></BuildAction>
<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{reference}</BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{reference}</BuildableProductRunnable></ProfileAction>
<AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
''', encoding='utf-8')
print(project)
