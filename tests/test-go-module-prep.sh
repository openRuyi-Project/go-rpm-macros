#!/usr/bin/bash
# SPDX-FileCopyrightText: (C) 2026 Institute of Software, Chinese Academy of Sciences (ISCAS)
# SPDX-FileCopyrightText: (C) 2026 openRuyi Project Contributors
#
# SPDX-License-Identifier: MIT

# Build declarative specs from local module ZIPs and check the resulting RPMs.

set -euo pipefail
export LC_ALL=C

repository=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
go=$(command -v go)

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    [ ! -f "$work/log" ] || tail -n 40 "$work/log" >&2
    exit 1
}

expect() {
    [ "$2" = "$3" ] || fail "$1"$'\nexpected:\n'"$2"$'\nactual:\n'"$3"
}

# The Go toolchain is the only archiver the package already build-requires.
mkdir -p "$work"/{tool,sources,specs,tmp}
cat >"$work/tool/zip.go" <<'GO'
package main

import (
	"archive/zip"
	"os"
	"strings"
)

// Usage: zip OUTPUT NAME=CONTENT...
func main() {
	f, err := os.Create(os.Args[1])
	if err != nil {
		panic(err)
	}
	z := zip.NewWriter(f)
	for _, arg := range os.Args[2:] {
		name, content, _ := strings.Cut(arg, "=")
		w, err := z.Create(name)
		if err != nil {
			panic(err)
		}
		if _, err := w.Write([]byte(content)); err != nil {
			panic(err)
		}
	}
	if err := z.Close(); err != nil {
		panic(err)
	}
}
GO
export GOCACHE="$work/gocache" GOPROXY=off GOTOOLCHAIN=local GOFLAGS='' GOWORK=off
GO111MODULE=off "$go" build -o "$work/mkzip" "$work/tool/zip.go"

root=example.test/project
root_go=$'package project\n\nconst Value = "old"\n'
root_test=$'package project\n\nimport "testing"\n\nfunc TestValue(t *testing.T) {\n\tif Value != "new" {\n\t\tt.Fatal(Value)\n\t}\n}\n'
sub_go=$'package sub\n\nimport "example.test/project/v2"\n\nconst Value = project.Value\n'
sub_test=$'package sub\n\nimport "testing"\n\nfunc TestValue(t *testing.T) {\n\tif Value != "new" {\n\t\tt.Fatal(Value)\n\t}\n}\n\nfunc TestBroken(t *testing.T) { t.Fatal("must be skipped") }\n'
"$work/mkzip" "$work/sources/root.zip" \
    "$root/v2@v2.1.0/go.mod=module $root/v2" "$root/v2@v2.1.0/LICENSE=root" \
    "$root/v2@v2.1.0/license.go=$root_go" "$root/v2@v2.1.0/value_test.go=$root_test"
"$work/mkzip" "$work/sources/sub.zip" \
    "$root/sub@v0.3.0/go.mod=module $root/sub" "$root/sub@v0.3.0/LICENSE=sub" \
    "$root/sub@v0.3.0/third_party/NOTICE=third" \
    "$root/sub@v0.3.0/testdata/LICENSE=fixture" \
    "$root/sub@v0.3.0/sub.go=$sub_go" "$root/sub@v0.3.0/sub_test.go=$sub_test"
"$work/mkzip" "$work/sources/overlap.zip" "$root@v1.0.0/sub/sub.go=package sub"
"$work/mkzip" "$work/sources/foreign.zip" "example.test/projectile@v1.0.0/a.go=package a"
"$work/mkzip" "$work/sources/archive.zip" "project-main/a.go=package a"
"$work/mkzip" "$work/sources/stray.zip" "$root@v1.0.0/a.go=package a" "other/b.go=package b"
mkdir "$work/project-1.0"
printf '%s' "$root_go" >"$work/project-1.0/value.go"
printf 'root' >"$work/project-1.0/LICENSE"
tar -C "$work" -czf "$work/sources/project-1.0.tar.gz" project-1.0
for file in v2/license.go value.go; do
    printf -- '--- a/%s\n+++ b/%s\n@@ -1,3 +1,3 @@\n package project\n \n-const Value = "old"\n+const Value = "new"\n' \
        "$file" "$file" >"$work/sources/$(basename "$file").patch"
done

rpmconfig=$(rpm --eval '%{_rpmconfigdir}')
fileattrs=$(rpm --eval '%{_fileattrsdir}')
stage="$work/rpmconfig"
mkdir -p "$stage"/{macros.d,fileattrs}
for entry in "$rpmconfig"/*; do
    case ${entry##*/} in
        go-rpm-*|macros.d|fileattrs) ;;
        *) ln -s "$entry" "$stage/" ;;
    esac
done
for entry in "$fileattrs"/*.attr; do
    [ ! -e "$entry" ] || [ "${entry##*/}" = go.attr ] || ln -s "$entry" "$stage/fileattrs/"
done
install -m 0755 "$repository"/go-rpm-* "$stage/"
install -m 0644 "$repository/go.attr" "$stage/fileattrs/"
install -m 0644 "$repository"/macros.* "$stage/macros.d/"

# spec NAME IMPORT_PATH MACROS TAGS LICENSE_FILES
spec() {
    cat >"$work/specs/$1.spec" <<SPEC
%define go_import_path $2
$3

Name:           $1
Version:        1.0
Release:        1
Summary:        Functional test fixture
License:        MIT
$4
BuildArch:      noarch
BuildSystem:    golangmodules

%description
Functional test fixture.

%files
%license $5
%{go_sys_gopath}/%{go_import_path}
SPEC
}

build() {
    rm -rf "$work/top"
    mkdir -p "$work/top"
    # RPM reloads its configuration for noarch specs, so use persistent paths.
    TMPDIR="$work/tmp" HOME="$work" rpmbuild -bb --nodeps \
        --macros "$stage/macros:$stage/platform/%{_target}/macros:$stage/macros.d/macros.*:$stage/fileattrs/*.attr" \
        --define "_rpmconfigdir $stage" --define "_fileattrsdir $stage/fileattrs" \
        --define "_topdir $work/top" --define "_sourcedir $work/sources" \
        --define "_buildshell /bin/bash" --define "__go $go" \
        --define "__spec_install_post %{nil}" \
        "$work/specs/$1.spec" >"$work/log" 2>&1
}

good() {
    build "$1" || fail "$1: build failed"
    package=$(find "$work/top/RPMS" -name '*.rpm')
    provides=$(rpm -qp --provides "$package" | grep '^go(' | sort || :)
    files=$(rpm -qpl "$package" | grep -E '/(LICENSE|NOTICE|_go_licenses.*|[^/]*\.orig)$' |
        sed 's|^/usr/share/||' | sort)
}

bad() {
    ! build "$1" || fail "$1: build unexpectedly succeeded"
    grep -qF -- "$2" "$work/log" || fail "$1: missing diagnostic: $2"
}

proxy=https://proxy.golang.org/x/@v
table="%global go_submodules %{expand:
$root/v2 2.1.0
$root/sub 0.3.0
}"

# Several modules: layout, patch, versions, licenses, check options, and the
# %check of one module importing another. Non-proxy Sources are left alone.
spec combined "$root" "$table" "Source0: $proxy/v2.1.0.zip#/root.zip
Source1: $proxy/v0.3.0.zip#/sub.zip
Source2: project-1.0.tar.gz
Patch0: license.go.patch
BuildOption(check): -skip '^(TestBroken|TestNothing)\$'" '_go_licenses/*'
good combined
expect 'combined Provides' "go($root/sub) = 0.3.0
go($root/v2) = 2.1.0" "$provides"
# The license directory carries the version only in some RPM configurations.
# shellcheck disable=SC2001
expect 'combined files' "gocode/src/$root/sub/LICENSE
gocode/src/$root/sub/testdata/LICENSE
gocode/src/$root/sub/third_party/NOTICE
gocode/src/$root/v2/LICENSE
licenses/combined-1.0/example.test/project/sub/LICENSE
licenses/combined-1.0/example.test/project/sub/third_party/NOTICE
licenses/combined-1.0/example.test/project/v2/LICENSE" \
    "$(sed 's|licenses/combined/|licenses/combined-1.0/|' <<<"$files")"
[ "$(grep -c '^ok' "$work/log")" -eq 2 ] || fail 'combined: expected two tested packages'

# One module: its ZIP root is the import path and needs no go_submodules.
spec single "$root/v2" '' "Source0: $proxy/v2.1.0.zip#/root.zip
Patch0: value.go.patch
BuildOption(check): -run NONE" LICENSE
sed -i 's|/value.go|/license.go|' "$work/sources/value.go.patch"
good single
expect 'single Provides' "go($root/v2) = 1.0" "$provides"
sed -i 's|/license.go|/value.go|' "$work/sources/value.go.patch"

# Ordinary archives still use %autosetup, including its BuildOption(prep).
spec tarball "$root" '' 'Source0: project-1.0.tar.gz
Patch0: value.go.patch
BuildOption(prep): -n %{name}-dir' LICENSE
good tarball
expect 'tarball Provides' "go($root) = 1.0" "$provides"
grep -qF 'cd tarball-dir' "$work/log" || fail 'tarball: BuildOption(prep) was ignored'

spec overlap "$root" "$table" "Source0: $proxy/v0.3.0.zip#/sub.zip
Source1: $proxy/v1.0.0.zip#/overlap.zip" '_go_licenses/*'
bad overlap "$root@v1.0.0 overwrites ./sub/sub.go of another module"
spec foreign "$root" '' "Source0: $proxy/v1.0.0.zip#/foreign.zip" LICENSE
bad foreign "module example.test/projectile is not below go_import_path $root"
spec archive "$root" '' "Source0: $proxy/v1.0.0.zip#/archive.zip" LICENSE
bad archive 'not a Go module ZIP'
spec stray "$root" '' "Source0: $proxy/v1.0.0.zip#/stray.zip" LICENSE
bad stray 'unexpected path in'

# %setup -T would silently drop an ordinary primary archive.
spec mixed "$root" "$table" "Source0: project-1.0.tar.gz
Source1: $proxy/v0.3.0.zip#/sub.zip" '_go_licenses/*'
bad mixed 'Source0 must be a Go module proxy ZIP when another Source is one: project-1.0.tar.gz'

printf 'All module prep tests passed.\n'
