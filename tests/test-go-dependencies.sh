#!/usr/bin/bash
# SPDX-FileCopyrightText: (C) 2026 Institute of Software, Chinese Academy of Sciences (ISCAS)
# SPDX-FileCopyrightText: (C) 2026 openRuyi Project Contributors
#
# SPDX-License-Identifier: MIT

# Build a spec whose dependencies are not installed and check the generated
# BuildRequires and the Requires of every subpackage.

set -euo pipefail
export LC_ALL=C

repository=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
go=$(command -v go)

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    [ ! -f "$work/log" ] || tail -n 40 "$work/log" >&2
    exit 1
}

expect() {
    [ "$2" = "$3" ] || fail "$1"$'\nexpected:\n'"$2"$'\nactual:\n'"$3"
}

root=example.test/project
tree="$work/project-1.0"
# source FILE PACKAGE IMPORT...
source_file() {
    local file=$tree/$1 package=$2
    shift 2
    mkdir -p "$(dirname "$file")"
    {
        printf 'package %s\n' "$package"
        [ $# -eq 0 ] || printf 'import _ "%s"\n' "$@"
        [ "$package" != main ] || printf 'func main() {}\n'
    } >"$file"
}

mkdir -p "$work"/{specs,sources,tmp}
source_file root.go project fmt "$root/internal/a" "$root/examples/helper" ext.test/root/pkg
source_file root_riscv64.go project ext.test/riscv
source_file root_windows.go project ext.test/windows
source_file root_tagged.go project ext.test/tagged
sed -i '1i //go:build special\n' "$tree/root_tagged.go"
source_file root_test.go project ext.test/testonly "$root/testdata/fixture"
source_file x_test.go project_test ext.test/xtest
source_file testdata/fixture/f.go fixture ext.test/fixture
source_file internal/a/a.go a ext.test/internal
source_file examples/helper/h.go helper ext.test/helper
source_file cmd/tool/main.go main ext.test/command
source_file cycle/c.go cycle "$root" ext.test/cycle
source_file cycle/c_test.go cycle ext.test/cycletest
source_file needed/n.go needed ext.test/needed
source_file needed/n_test.go needed ext.test/neededtest
source_file user/u.go user "$root/needed" "$root/elsewhere"
tar -C "$work" -czf "$work/sources/project-1.0.tar.gz" project-1.0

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

# spec NAME MACROS GENERATE_ARGUMENTS [GENERATE_SECTION]
spec() {
    cat >"$work/specs/$1.spec" <<SPEC
%define go_import_path $root
$2

Name:           $1
Version:        1.0
Release:        1
Summary:        Functional test fixture
License:        MIT
Source0:        project-1.0.tar.gz
BuildArch:      noarch
BuildSystem:    golangmodules

%description
Functional test fixture.

%package        cycle
Summary:        Split to break a cycle

%description    cycle
Functional test fixture.

${4-%generate_buildrequires
%go_generate_buildrequires $3}

%check

%files
%{go_sys_gopath}/%{go_import_path}
%exclude %{go_sys_gopath}/%{go_import_path}/cycle

%files cycle
%{go_sys_gopath}/%{go_import_path}/cycle
SPEC
}

# build NAME RPMBUILD_STAGE
build() {
    rm -rf "$work/top"
    mkdir -p "$work/top"
    TMPDIR="$work/tmp" HOME="$work" GOCACHE="$work/gocache" rpmbuild "$2" --nodeps \
        --macros "$stage/macros:$stage/platform/%{_target}/macros:$stage/macros.d/macros.*:$stage/fileattrs/*.attr" \
        --define "_rpmconfigdir $stage" --define "_fileattrsdir $stage/fileattrs" \
        --define "_topdir $work/top" --define "_sourcedir $work/sources" \
        --define "_buildshell /bin/bash" --define "__go $go" \
        --define "__spec_install_post %{nil}" \
        "$work/specs/$1.spec" >"$work/log" 2>&1
}

go_requires() {
    rpm -qp --requires "$1" | grep '^go(' | sort || :
}

buildrequires() {
    local status=0
    build "$1" -br || status=$?
    # rpmbuild reports generated BuildRequires with this status.
    [ "$status" -eq 11 ] || fail "$1: rpmbuild -br exited with $status"
    go_requires "$work"/top/SRPMS/*.buildreqs.nosrc.rpm
}

# Everything but other platforms and disabled build tags is a BuildRequires.
spec all '' ''
expect 'all BuildRequires' "go($root/elsewhere)
go(ext.test/command)
go(ext.test/cycle)
go(ext.test/cycletest)
go(ext.test/fixture)
go(ext.test/helper)
go(ext.test/internal)
go(ext.test/needed)
go(ext.test/neededtest)
go(ext.test/riscv)
go(ext.test/root/pkg)
go(ext.test/testonly)
go(ext.test/xtest)" "$(buildrequires all)"

# A skipped package contributes only what a tested package imports from it.
spec excluded "%define go_test_exclude_glob %{shrink:
    $root/cycle*
    $root/cmd/*
}
%define go_test_exclude $root/needed" '-t special'
expect 'excluded BuildRequires' "go($root/elsewhere)
go(ext.test/fixture)
go(ext.test/helper)
go(ext.test/internal)
go(ext.test/needed)
go(ext.test/riscv)
go(ext.test/root/pkg)
go(ext.test/tagged)
go(ext.test/testonly)
go(ext.test/xtest)" "$(buildrequires excluded)"

spec included "%define go_test_include $root/internal/a" ''
expect 'included BuildRequires' 'go(ext.test/internal)' "$(buildrequires included)"

spec subdirectory '' "-i $root/needed -C needed"
expect 'subdirectory BuildRequires' 'go(ext.test/needed)
go(ext.test/neededtest)' "$(buildrequires subdirectory)"

# The one-line form is the same section, and OBS must recognize it unexpanded.
spec one-line '' '' "%generate_buildrequires_go -i $root/needed -C needed"
expect 'one-line BuildRequires' 'go(ext.test/needed)
go(ext.test/neededtest)' "$(buildrequires one-line)"
grep -qE '^%generate_buildrequires' "$work/specs/one-line.spec" || fail 'one-line: OBS would not see the section'

# Requires follow the files of each subpackage and ignore tests, commands and
# examples, except for an example that a library imports.
build all -bb || fail 'all: build failed'
expect 'main Requires' "go($root/elsewhere)
go($root/internal/a)
go($root/needed)
go(ext.test/helper)
go(ext.test/internal)
go(ext.test/needed)
go(ext.test/riscv)
go(ext.test/root/pkg)" "$(go_requires "$work"/top/RPMS/noarch/all-1.0-1.noarch.rpm)"
expect 'subpackage Requires' "go($root)
go(ext.test/cycle)" "$(go_requires "$work"/top/RPMS/noarch/all-cycle-1.0-1.noarch.rpm)"

printf 'All dependency tests passed.\n'
