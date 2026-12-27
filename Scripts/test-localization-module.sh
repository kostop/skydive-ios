# Build the real localization module for standalone Swift compiler tests.
# Sourced by host-side tests after they allocate their own temporary directory.
compile_localization_module() {
    local output="$1"
    local suffix
    case "$(uname -s)" in
        Darwin) suffix=dylib ;;
        *) suffix=so ;;
    esac
    swiftc -swift-version 6 -emit-module -emit-library \
        -module-name SkydiveLocalization Sources/SkydiveLocalization/*.swift \
        -o "$output/libSkydiveLocalization.$suffix" \
        -emit-module-path "$output/SkydiveLocalization.swiftmodule"
    localization_flags=(-I "$output" -L "$output" -lSkydiveLocalization \
        -Xlinker -rpath -Xlinker "$output")
}
