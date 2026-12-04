#!/usr/bin/env python3
"""Generates MyCloudStorage.xcodeproj from the Sources folder.

Two targets:
  * MyCloudStorage            - the SwiftUI app (CloudCore + MyCloudStorageApp sources)
  * MyCloudStorageFileProvider - the Finder File Provider extension (CloudCore + FileProviderExtension sources),
                                 embedded in the app's PlugIns folder.

CloudCore is compiled directly into both targets, so there is no framework to sign or embed.
Run again after adding or removing Swift files:   python3 Scripts/generate_xcodeproj.py
Unit tests run with SwiftPM (see Docs/BUILD.md), not from this project.
"""
import hashlib
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROJECT = os.path.join(ROOT, "MyCloudStorage.xcodeproj")


def uid(*parts):
    return hashlib.md5("/".join(parts).encode()).hexdigest()[:24].upper()


def q(s):
    """Quote a pbxproj string when needed."""
    if s and all(c.isalnum() or c in "._/" for c in s):
        return s
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def swift_files(folder):
    out = []
    for dirpath, _, files in os.walk(os.path.join(ROOT, folder)):
        for f in sorted(files):
            if f.endswith(".swift"):
                out.append(os.path.relpath(os.path.join(dirpath, f), ROOT))
    return sorted(out)


objects = {}          # id -> (isa, dict)


def add(oid, isa, **fields):
    objects[oid] = (isa, fields)
    return oid


# ---------- file references and groups ----------
groups = {}           # relative dir -> group id
group_children = {}   # group id -> [child ids]


def group_for(rel_dir):
    if rel_dir in groups:
        return groups[rel_dir]
    gid = uid("group", rel_dir)
    groups[rel_dir] = gid
    group_children[gid] = []
    if rel_dir:
        group_children[group_for(os.path.dirname(rel_dir))].append(gid)
    return gid


main_group = group_for("")
file_refs = {}
FILE_TYPES = {".swift": "sourcecode.swift", ".plist": "text.plist.xml",
              ".entitlements": "text.plist.entitlements", ".xcconfig": "text.xcconfig"}


def file_ref(rel_path):
    if rel_path in file_refs:
        return file_refs[rel_path]
    fid = uid("file", rel_path)
    ext = os.path.splitext(rel_path)[1]
    add(fid, "PBXFileReference", lastKnownFileType=FILE_TYPES.get(ext, "text"),
        path=os.path.basename(rel_path), sourceTree="<group>")
    group_children[group_for(os.path.dirname(rel_path))].append(fid)
    file_refs[rel_path] = fid
    return fid


core = swift_files("Sources/CloudCore")
app_src = swift_files("Sources/MyCloudStorageApp")
ext_src = swift_files("Sources/FileProviderExtension")
if not app_src or not ext_src or not core:
    sys.exit("Sources are missing; run from the repository.")

for extra in ["App/Info.plist", "App/MyCloudStorage.entitlements", "Extension/Info.plist",
              "Extension/FileProvider.entitlements", "Config/Signing.xcconfig", "Config/Google.example.xcconfig"]:
    file_ref(extra)
signing_ref = file_refs["Config/Signing.xcconfig"]

sqlite_ref = add(uid("sdk", "libsqlite3"), "PBXFileReference", lastKnownFileType="sourcecode.text-based-dylib-definition",
                 name="libsqlite3.tbd", path="usr/lib/libsqlite3.tbd", sourceTree="SDKROOT")
frameworks_group = add(uid("group", "Frameworks"), "PBXGroup", children=[sqlite_ref], name="Frameworks",
                       sourceTree="<group>")

app_product = add(uid("product", "app"), "PBXFileReference", explicitFileType="wrapper.application",
                  includeInIndex="0", path="MyCloudStorage.app", sourceTree="BUILT_PRODUCTS_DIR")
ext_product = add(uid("product", "ext"), "PBXFileReference", explicitFileType="wrapper.app-extension",
                  includeInIndex="0", path="MyCloudStorageFileProvider.appex", sourceTree="BUILT_PRODUCTS_DIR")
products_group = add(uid("group", "Products"), "PBXGroup", children=[app_product, ext_product], name="Products",
                     sourceTree="<group>")


# ---------- targets ----------
def sources_phase(target, files):
    build_files = [add(uid("bf", target, rel), "PBXBuildFile", fileRef=file_ref(rel)) for rel in files]
    return add(uid("phase", target, "sources"), "PBXSourcesBuildPhase", buildActionMask="2147483647",
               files=build_files, runOnlyForDeploymentPostprocessing="0")


def frameworks_phase(target):
    bf = add(uid("bf", target, "sqlite"), "PBXBuildFile", fileRef=sqlite_ref)
    return add(uid("phase", target, "frameworks"), "PBXFrameworksBuildPhase", buildActionMask="2147483647",
               files=[bf], runOnlyForDeploymentPostprocessing="0")


def resources_phase(target):
    return add(uid("phase", target, "resources"), "PBXResourcesBuildPhase", buildActionMask="2147483647",
               files=[], runOnlyForDeploymentPostprocessing="0")


def config_list(name, debug, release, base=None):
    def cfg(cname, settings):
        fields = {"buildSettings": settings, "name": cname}
        if base:
            fields["baseConfigurationReference"] = base
        return add(uid("config", name, cname), "XCBuildConfiguration", **fields)
    return add(uid("configlist", name), "XCConfigurationList",
               buildConfigurations=[cfg("Debug", debug), cfg("Release", release)],
               defaultConfigurationIsVisible="0", defaultConfigurationName="Release")


common_target = {
    "SWIFT_VERSION": "5.0",
    "GENERATE_INFOPLIST_FILE": "NO",
    "ENABLE_HARDENED_RUNTIME": "YES",
    "CODE_SIGN_STYLE": "Automatic",
    "COMBINE_HIDPI_IMAGES": "YES",
    "SWIFT_EMIT_LOC_STRINGS": "NO",
}
ext_settings = dict(common_target, **{
    "PRODUCT_NAME": "MyCloudStorageFileProvider",
    "PRODUCT_BUNDLE_IDENTIFIER": "$(MCS_EXTENSION_BUNDLE_ID)",
    "INFOPLIST_FILE": "Extension/Info.plist",
    "CODE_SIGN_ENTITLEMENTS": "Extension/FileProvider.entitlements",
    "SKIP_INSTALL": "YES",
    "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/../Frameworks",
                                "@executable_path/../../../../Frameworks"],
})
app_settings = dict(common_target, **{
    "PRODUCT_NAME": "MyCloudStorage",
    "PRODUCT_BUNDLE_IDENTIFIER": "$(MCS_APP_BUNDLE_ID)",
    "INFOPLIST_FILE": "App/Info.plist",
    "CODE_SIGN_ENTITLEMENTS": "App/MyCloudStorage.entitlements",
    "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/../Frameworks"],
})

ext_target = uid("target", "ext")
add(ext_target, "PBXNativeTarget",
    buildConfigurationList=config_list("ext", dict(ext_settings, SWIFT_OPTIMIZATION_LEVEL="-Onone"), ext_settings),
    buildPhases=[sources_phase("ext", core + ext_src), frameworks_phase("ext"), resources_phase("ext")],
    buildRules=[], dependencies=[], name="MyCloudStorageFileProvider", productName="MyCloudStorageFileProvider",
    productReference=ext_product, productType="com.apple.product-type.app-extension")

proxy = add(uid("proxy", "ext"), "PBXContainerItemProxy", containerPortal=uid("project"), proxyType="1",
            remoteGlobalIDString=ext_target, remoteInfo="MyCloudStorageFileProvider")
dependency = add(uid("dep", "ext"), "PBXTargetDependency", target=ext_target, targetProxy=proxy)
embed_bf = add(uid("bf", "app", "embed-ext"), "PBXBuildFile", fileRef=ext_product,
               settings={"ATTRIBUTES": ["RemoveHeadersOnCopy"]})
embed_phase = add(uid("phase", "app", "embed"), "PBXCopyFilesBuildPhase", buildActionMask="2147483647",
                  dstPath="", dstSubfolderSpec="13", files=[embed_bf], name="Embed Foundation Extensions",
                  runOnlyForDeploymentPostprocessing="0")

app_target = uid("target", "app")
add(app_target, "PBXNativeTarget",
    buildConfigurationList=config_list("app", dict(app_settings, SWIFT_OPTIMIZATION_LEVEL="-Onone"), app_settings),
    buildPhases=[sources_phase("app", core + app_src), frameworks_phase("app"), resources_phase("app"), embed_phase],
    buildRules=[], dependencies=[dependency], name="MyCloudStorage", productName="MyCloudStorage",
    productReference=app_product, productType="com.apple.product-type.application")

# ---------- project ----------
project_common = {
    "ALWAYS_SEARCH_USER_PATHS": "NO",
    "CLANG_ENABLE_MODULES": "YES",
    "MACOSX_DEPLOYMENT_TARGET": "15.0",
    "SDKROOT": "macosx",
    "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
}
project_debug = dict(project_common, DEBUG_INFORMATION_FORMAT="dwarf", ONLY_ACTIVE_ARCH="YES",
                     SWIFT_ACTIVE_COMPILATION_CONDITIONS="DEBUG", ENABLE_TESTABILITY="YES")
project_release = dict(project_common, DEBUG_INFORMATION_FORMAT="dwarf-with-dsym",
                       SWIFT_COMPILATION_MODE="wholemodule")

for rel_dir, gid in groups.items():
    children = group_children[gid]
    if rel_dir == "":
        add(gid, "PBXGroup", children=children + [frameworks_group, products_group], sourceTree="<group>")
    else:
        add(gid, "PBXGroup", children=children, path=os.path.basename(rel_dir), sourceTree="<group>")

add(uid("project"), "PBXProject",
    attributes={"BuildIndependentTargetsInParallel": "1", "LastSwiftUpdateCheck": "1600", "LastUpgradeCheck": "1600"},
    buildConfigurationList=config_list("project", project_debug, project_release, base=signing_ref),
    compatibilityVersion="Xcode 14.0", developmentRegion="en", hasScannedForEncodings="0",
    knownRegions=["en", "Base"], mainGroup=main_group, productRefGroup=products_group,
    projectDirPath="", projectRoot="", targets=[app_target, ext_target])


# ---------- serialise ----------
def render(value, indent):
    pad = "\t" * indent
    if isinstance(value, dict):
        inner = "".join(f"{pad}\t{q(k)} = {render(v, indent + 1)};\n" for k, v in value.items())
        return "{\n" + inner + pad + "}"
    if isinstance(value, list):
        inner = "".join(f"{pad}\t{render(v, indent + 1)},\n" for v in value)
        return "(\n" + inner + pad + ")"
    return q(str(value))


lines = ["// !$*UTF8*$!", "{", "\tarchiveVersion = 1;", "\tclasses = {", "\t};", "\tobjectVersion = 56;", "\tobjects = {"]
by_isa = {}
for oid, (isa, fields) in objects.items():
    by_isa.setdefault(isa, []).append((oid, fields))
for isa in sorted(by_isa):
    lines.append(f"\n/* Begin {isa} section */")
    for oid, fields in sorted(by_isa[isa]):
        lines.append(f"\t\t{oid} = {render(dict(isa=isa, **fields), 2)};")
    lines.append(f"/* End {isa} section */")
lines += ["\t};", f"\trootObject = {uid('project')};", "}", ""]

os.makedirs(PROJECT, exist_ok=True)
with open(os.path.join(PROJECT, "project.pbxproj"), "w") as f:
    f.write("\n".join(lines))

scheme_dir = os.path.join(PROJECT, "xcshareddata", "xcschemes")
os.makedirs(scheme_dir, exist_ok=True)
ref = (f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{app_target}" '
       'BuildableName="MyCloudStorage.app" BlueprintName="MyCloudStorage" '
       'ReferencedContainer="container:MyCloudStorage.xcodeproj"></BuildableReference>')
with open(os.path.join(scheme_dir, "MyCloudStorage.xcscheme"), "w") as f:
    f.write(f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
            {ref}
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         {ref}
      </BuildableProductRunnable>
   </LaunchAction>
   <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES">
   </ArchiveAction>
</Scheme>
""")
print(f"Wrote {PROJECT} ({len(core)} core, {len(app_src)} app, {len(ext_src)} extension files)")
