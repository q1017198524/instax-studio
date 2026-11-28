from pathlib import Path
import re
import sys


def insert_before_build_types(source: str, block_factory) -> str:
    match = re.search(r"(?m)^(?P<indent>[ \t]*)buildTypes\s*\{", source)
    if not match:
        raise SystemExit("Could not find the Android buildTypes block")
    indent = match.group("indent")
    block = block_factory(indent)
    return source[:match.start()] + block + source[match.start():]


if len(sys.argv) != 2:
    raise SystemExit("usage: configure_android_signing.py <android/app directory>")

app_dir = Path(sys.argv[1])
kts = app_dir / "build.gradle.kts"
groovy = app_dir / "build.gradle"
gradle = kts if kts.exists() else groovy
if not gradle.exists():
    raise SystemExit(f"Gradle file not found under {app_dir}")

text = gradle.read_text(encoding="utf-8")
if "android {" not in text:
    raise SystemExit("Android Gradle block not found")

if gradle.suffix == ".kts":
    # Gradle Kotlin DSL 中 `java` 指向 JavaPluginExtension，`java.util.Properties` 无法编译，
    # 必须显式 import 后使用短名。
    if "import java.util.Properties" not in text:
        text = "import java.io.FileInputStream\nimport java.util.Properties\n\n" + text
    loader = "\n".join([
        "val keystoreProperties = Properties()",
        'val keystorePropertiesFile = rootProject.file("key.properties")',
        "if (keystorePropertiesFile.exists()) keystoreProperties.load(FileInputStream(keystorePropertiesFile))",
    ]) + "\n"
    if "val keystoreProperties =" not in text:
        text = text.replace("android {", loader + "\nandroid {", 1)

    if 'keyAlias = keystoreProperties["keyAlias"]' not in text:
        def signing_block(indent: str) -> str:
            inner = indent + "    "
            deeper = inner + "    "
            return "\n".join([
                indent + "signingConfigs {",
                inner + 'create("release") {',
                deeper + 'keyAlias = keystoreProperties["keyAlias"] as String',
                deeper + 'keyPassword = keystoreProperties["keyPassword"] as String',
                deeper + 'storeFile = file(keystoreProperties["storeFile"] as String)',
                deeper + 'storePassword = keystoreProperties["storePassword"] as String',
                inner + "}",
                indent + "}",
                "",
            ])
        text = insert_before_build_types(text, signing_block)

    text = text.replace(
        'signingConfig = signingConfigs.getByName("debug")',
        'signingConfig = signingConfigs.getByName("release")',
    )
else:
    loader = "\n".join([
        "def keystoreProperties = new java.util.Properties()",
        "def keystorePropertiesFile = rootProject.file('key.properties')",
        "if (keystorePropertiesFile.exists()) keystoreProperties.load(new java.io.FileInputStream(keystorePropertiesFile))",
    ]) + "\n"
    if "def keystoreProperties =" not in text:
        text = text.replace("android {", loader + "\nandroid {", 1)

    if "keyAlias keystoreProperties['keyAlias']" not in text:
        def signing_block(indent: str) -> str:
            inner = indent + "    "
            deeper = inner + "    "
            return "\n".join([
                indent + "signingConfigs {",
                inner + "release {",
                deeper + "keyAlias keystoreProperties['keyAlias']",
                deeper + "keyPassword keystoreProperties['keyPassword']",
                deeper + "storeFile file(keystoreProperties['storeFile'])",
                deeper + "storePassword keystoreProperties['storePassword']",
                inner + "}",
                indent + "}",
                "",
            ])
        text = insert_before_build_types(text, signing_block)

    text = text.replace("signingConfig signingConfigs.debug", "signingConfig signingConfigs.release")

gradle.write_text(text, encoding="utf-8")
print(f"Configured Android release signing in {gradle}")
