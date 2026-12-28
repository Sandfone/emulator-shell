#!/usr/bin/env python3
"""Looks through a SwiftPM build folder for async functions that several modules define under one symbol
name with async frames of different sizes: the linker keeps one definition, and a caller in another module,
which reserved its own module's size, then runs it in a frame of the wrong size. That has aborted the app
in swift_task_dealloc ("freed pointer was not the last allocation"); see `Task.pause(for:)`.

Usage: check-async-symbols.py <bin folder of swift build>   (exit status 1 if any is found)
The native build system keeps objects in <bin>/<Module>.build; Swift Build (the default from Swift 6.4) keeps
them in .build/out/Intermediates.noindex/<package>.build/<config>/<Module>-?.build/Objects-normal/<arch>, one
folder per processor of a universal build, and each processor is checked on its own."""
import collections, glob, os, re, struct, subprocess, sys


def section(obj, segment, name):
    """The bytes of a section, by address."""
    memory = {}
    dump = subprocess.run(["otool", "-X", "-s", segment, name, obj], capture_output=True, text=True).stdout
    for line in dump.splitlines():
        parts = line.split()
        if len(parts) < 2:
            continue
        address = int(parts[0], 16)
        for word in parts[1:]:
            data = bytes.fromhex(word)
            # otool prints some sections as little-endian 32-bit words.
            for byte in (data[::-1] if len(data) == 4 else data):
                memory[address] = byte
                address += 1
    return memory


def object_sets(folder):
    """{label: [(module, object file)]}: one set for the native layout, one per processor for Swift Build's."""
    native = glob.glob(folder + "/*.build/**/*.o", recursive=True)
    if native:
        return {"": [(re.search(r"/([^/]+)\.build/", obj).group(1), obj) for obj in native]}
    config = os.path.basename(os.path.normpath(folder))
    intermediates = os.path.join(folder, "../../Intermediates.noindex")
    sets = collections.defaultdict(list)
    for obj in glob.glob(f"{intermediates}/*.build/{config}/*.build/Objects-normal/*/**/*.o", recursive=True):
        found = re.search(r"/([^/]+?)(?:-[a-z])?\.build/Objects-normal/([^/]+)/", obj)
        sets[found.group(2)].append((found.group(1), obj))
    return sets


def main(folder):
    sets = object_sets(folder)
    if not sets:
        print(f"error: no object files found for {folder}", file=sys.stderr)
        return 1
    status = 0
    for arch, objects in sorted(sets.items()):
        print(f"checking {len(objects)} object files{' for ' + arch if arch else ''}", file=sys.stderr)
        status |= check(objects)
    return status


def check(objects):
    # An async function pointer (symbol suffix "Tu") is {relative code offset, frame size}, 32 bits each.
    definitions = collections.defaultdict(set)
    for module, obj in objects:
        symbols = subprocess.run(["nm", "-m", obj], capture_output=True, text=True).stdout
        sections = {}
        for line in symbols.splitlines():
            if not line.endswith("Tu") or "undefined" in line or "non-external" in line or "external" not in line:
                continue
            where = re.search(r"\((\w+),(\w+)\)", line)
            if not where:
                continue
            if where.groups() not in sections:
                sections[where.groups()] = section(obj, *where.groups())
            address = int(line.split()[0], 16) + 4
            size = struct.unpack("<I", bytes(sections[where.groups()].get(address + i, 0) for i in range(4)))[0]
            definitions[line.split()[-1]].add((module, size))
    conflicts = {s: d for s, d in definitions.items() if len({size for _, size in d}) > 1}
    for symbol, found in sorted(conflicts.items()):
        name = subprocess.run(["xcrun", "swift-demangle", "--simplified", symbol[1:]], capture_output=True, text=True)
        print(f"error: {name.stdout.strip() or symbol}", file=sys.stderr)
        for module, size in sorted(found):
            print(f"    {module}: {size} bytes", file=sys.stderr)
    if conflicts:
        print("These async functions are defined in several modules with frames of different sizes; the linker "
              "keeps one, and callers in the other modules will corrupt their task's memory. Keep this app's "
              "code from calling them (see Task.pause(for:) in EmulatorClient.swift).", file=sys.stderr)
    return 1 if conflicts else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
