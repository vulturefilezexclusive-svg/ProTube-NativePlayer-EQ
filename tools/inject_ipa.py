#!/usr/bin/env python3
"""Inject ProTubeEQ.dylib into an IPA by appending a Mach-O load command.

Usage:
    inject_ipa.py <base.ipa> <dylib> <output.ipa> [--weak]

Stdlib only. The base IPA is never modified. The output IPA is NOT signed;
re-sign it with your sideloading tool (e.g. iLoader) before installing.

How it works:
  * Locates Payload/<App>.app and its main executable (via Info.plist
    CFBundleExecutable, falling back to the .app bundle name).
  * Verifies the executable is a thin arm64 Mach-O 64 (magic 0xfeedfacf).
  * Appends an LC_LOAD_DYLIB (or LC_LOAD_WEAK_DYLIB with --weak) command for
    @executable_path/Frameworks/ProTubeEQ.dylib into the zero padding between
    the end of the existing load commands and the first section's file
    offset, bumping ncmds/sizeofcmds. Fails if that padding is too small or
    not actually zero.
  * If a ProTubeEQ load command already exists it is left in place (same
    type/path) or rewritten in place (different type/path, if it fits), so
    re-running the injector does not stack duplicate commands.
  * Copies the dylib to Payload/<App>.app/Frameworks/ProTubeEQ.dylib
    (replacing any existing copy) and re-zips everything else unchanged,
    streaming entries so memory use stays small.
  * Re-opens the output, re-parses the executable, lists its load commands,
    and prints a summary plus the output SHA-256.
"""

import argparse
import hashlib
import os
import plistlib
import shutil
import struct
import sys
import zipfile

DYLIB_NAME = "ProTubeEQ.dylib"
DYLIB_PATH = "@executable_path/Frameworks/" + DYLIB_NAME

MH_MAGIC_64 = 0xFEEDFACF
MH_CIGAM_64 = 0xCFFAEDFE  # byte-swapped 64-bit
FAT_MAGIC = 0xCAFEBABE
CPU_TYPE_ARM64 = 0x0100000C
MH_EXECUTE = 0x2

LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0xC
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_REEXPORT_DYLIB = 0x8000001F
LC_LOAD_UPWARD_DYLIB = 0x80000023
DYLIB_LOAD_COMMANDS = {
    LC_LOAD_DYLIB: "LC_LOAD_DYLIB",
    LC_LOAD_WEAK_DYLIB: "LC_LOAD_WEAK_DYLIB",
    LC_REEXPORT_DYLIB: "LC_REEXPORT_DYLIB",
    LC_LOAD_UPWARD_DYLIB: "LC_LOAD_UPWARD_DYLIB",
}

HEADER_SIZE = 32          # sizeof(struct mach_header_64)
DYLIB_CMD_SIZE = 24       # sizeof(struct dylib_command) before the path string
SEGMENT_CMD_SIZE = 72     # sizeof(struct segment_command_64)
SECTION_SIZE = 80         # sizeof(struct section_64)
CHUNK = 64 * 1024


class InjectError(Exception):
    pass


def align8(n):
    return (n + 7) & ~7


def make_dylib_command(cmd_type, cmdsize=None):
    path = DYLIB_PATH.encode("utf-8") + b"\x00"
    needed = align8(DYLIB_CMD_SIZE + len(path))
    if cmdsize is None:
        cmdsize = needed
    if cmdsize < needed:
        raise InjectError(
            "existing ProTubeEQ load command is %d bytes but %d are needed "
            "for %s; cannot rewrite it in place" % (cmdsize, needed, DYLIB_PATH)
        )
    # struct dylib_command { uint32 cmd, cmdsize; struct dylib {
    #   lc_str name; uint32 timestamp, current_version, compatibility_version; } }
    blob = struct.pack(
        "<IIIIII", cmd_type, cmdsize, DYLIB_CMD_SIZE, 2, 0x10000, 0x10000
    ) + path
    return blob + b"\x00" * (cmdsize - len(blob))


class MachO:
    """Parsed mach_header_64 + load commands from a prefix of the executable."""

    def __init__(self, prefix, source_desc):
        if len(prefix) < HEADER_SIZE:
            raise InjectError("%s: file too small for a Mach-O header" % source_desc)
        (self.magic, self.cputype, self.cpusubtype, self.filetype,
         self.ncmds, self.sizeofcmds, self.flags, self.reserved) = struct.unpack_from(
            "<IiiIIIII", prefix, 0)
        if self.magic == FAT_MAGIC:
            raise InjectError(
                "%s: fat/universal binary; a thin arm64 executable is required"
                % source_desc)
        if self.magic == MH_CIGAM_64:
            raise InjectError(
                "%s: byte-swapped Mach-O 64; a little-endian arm64 executable "
                "is required" % source_desc)
        if self.magic != MH_MAGIC_64:
            raise InjectError(
                "%s: bad Mach-O magic 0x%08x (expected 0x%08x)"
                % (source_desc, self.magic, MH_MAGIC_64))
        if self.cputype != CPU_TYPE_ARM64:
            raise InjectError(
                "%s: CPU type 0x%08x is not arm64 (0x%08x)"
                % (source_desc, self.cputype, CPU_TYPE_ARM64))
        if self.filetype != MH_EXECUTE:
            print("warning: %s: filetype is %d, not MH_EXECUTE (2)"
                  % (source_desc, self.filetype), file=sys.stderr)
        if self.ncmds > 4096 or self.sizeofcmds > 16 * 1024 * 1024:
            raise InjectError(
                "%s: implausible header (ncmds=%d, sizeofcmds=%d)"
                % (source_desc, self.ncmds, self.sizeofcmds))
        self.cmds_end = HEADER_SIZE + self.sizeofcmds
        if len(prefix) < self.cmds_end:
            raise InjectError(
                "%s: truncated load commands (need %d bytes, have %d)"
                % (source_desc, self.cmds_end, len(prefix)))
        self.commands = []  # (offset, cmd, cmdsize, dylib_path_or_None)
        self.first_section_offset = None
        offset = HEADER_SIZE
        for i in range(self.ncmds):
            if offset + 8 > self.cmds_end:
                raise InjectError(
                    "%s: load command %d overruns sizeofcmds" % (source_desc, i))
            cmd, cmdsize = struct.unpack_from("<II", prefix, offset)
            if cmdsize < 8 or cmdsize % 8 != 0 or offset + cmdsize > self.cmds_end:
                raise InjectError(
                    "%s: load command %d has invalid cmdsize %d"
                    % (source_desc, i, cmdsize))
            path = None
            if cmd in DYLIB_LOAD_COMMANDS:
                path = self._dylib_path(prefix, offset, cmdsize, source_desc)
            elif cmd == LC_SEGMENT_64:
                self._scan_sections(prefix, offset, cmdsize, source_desc)
            self.commands.append((offset, cmd, cmdsize, path))
            offset += cmdsize
        if offset != self.cmds_end:
            raise InjectError(
                "%s: load commands end at %d but sizeofcmds ends at %d"
                % (source_desc, offset, self.cmds_end))

    @staticmethod
    def _dylib_path(prefix, offset, cmdsize, source_desc):
        if cmdsize < DYLIB_CMD_SIZE:
            raise InjectError(
                "%s: dylib load command at %d too small (%d bytes)"
                % (source_desc, offset, cmdsize))
        name_off = struct.unpack_from("<I", prefix, offset + 8)[0]
        if name_off >= cmdsize:
            raise InjectError(
                "%s: dylib name offset %d outside command at %d"
                % (source_desc, name_off, offset))
        raw = prefix[offset + name_off:offset + cmdsize]
        nul = raw.find(b"\x00")
        if nul >= 0:
            raw = raw[:nul]
        return raw.decode("utf-8", "replace")

    def _scan_sections(self, prefix, offset, cmdsize, source_desc):
        if cmdsize < SEGMENT_CMD_SIZE:
            raise InjectError(
                "%s: LC_SEGMENT_64 at %d too small (%d bytes)"
                % (source_desc, offset, cmdsize))
        nsects = struct.unpack_from("<I", prefix, offset + 64)[0]
        if SEGMENT_CMD_SIZE + nsects * SECTION_SIZE > cmdsize:
            raise InjectError(
                "%s: LC_SEGMENT_64 at %d claims %d sections but cmdsize is %d"
                % (source_desc, offset, nsects, cmdsize))
        for s in range(nsects):
            sect = offset + SEGMENT_CMD_SIZE + s * SECTION_SIZE
            # section_64: sectname[16] segname[16] addr size offset(4) ...
            sect_offset = struct.unpack_from("<I", prefix, sect + 48)[0]
            if sect_offset == 0:
                continue  # e.g. __bss: occupies no file bytes
            if (self.first_section_offset is None
                    or sect_offset < self.first_section_offset):
                self.first_section_offset = sect_offset

    def protube_commands(self):
        return [c for c in self.commands
                if c[3] is not None and DYLIB_NAME in c[3]]


def read_prefix(zf, info, length):
    """Read the first `length` bytes of a zip entry."""
    chunks = []
    remaining = length
    with zf.open(info, "r") as fh:
        while remaining > 0:
            chunk = fh.read(min(CHUNK, remaining))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
    return b"".join(chunks)


def find_app(zf):
    """Return (app_prefix, executable_entry_name). app_prefix ends with '/'."""
    apps = set()
    for name in zf.namelist():
        parts = name.split("/")
        if len(parts) >= 3 and parts[0] == "Payload" and parts[1].endswith(".app"):
            apps.add("Payload/" + parts[1] + "/")
    if not apps:
        raise InjectError("no Payload/*.app bundle found in IPA")
    if len(apps) > 1:
        raise InjectError(
            "multiple .app bundles in IPA, refusing to guess: %s"
            % ", ".join(sorted(apps)))
    app_prefix = apps.pop()

    exe_name = None
    plist_name = app_prefix + "Info.plist"
    if plist_name in zf.namelist():
        try:
            plist = plistlib.loads(zf.read(plist_name))
            exe_name = plist.get("CFBundleExecutable")
        except Exception as exc:  # plistlib raises several types
            print("warning: could not parse %s (%s); falling back to bundle name"
                  % (plist_name, exc), file=sys.stderr)
    if not exe_name:
        exe_name = app_prefix[len("Payload/"):-len(".app/")]
    exe_entry = app_prefix + exe_name
    if exe_entry not in zf.namelist():
        raise InjectError(
            "main executable %r not found in IPA (CFBundleExecutable=%r)"
            % (exe_entry, exe_name))
    return app_prefix, exe_entry


def patch_executable(zf, exe_info, weak):
    """Return (patched_prefix_bytes, action_description).

    patched_prefix replaces the first len(patched_prefix) bytes of the
    executable; the remainder is copied verbatim.
    """
    cmd_type = LC_LOAD_WEAK_DYLIB if weak else LC_LOAD_DYLIB
    # First read just the header to learn sizeofcmds, then the full command
    # region plus room for one appended command (to check the padding).
    header = read_prefix(zf, exe_info, HEADER_SIZE)
    if len(header) < HEADER_SIZE:
        raise InjectError("main executable is smaller than a Mach-O header")
    sizeofcmds = struct.unpack_from("<I", header, 20)[0]
    new_cmd = make_dylib_command(cmd_type)
    prefix_len = HEADER_SIZE + sizeofcmds + len(new_cmd)
    prefix = bytearray(read_prefix(zf, exe_info, prefix_len))
    if len(prefix) < HEADER_SIZE + sizeofcmds:
        raise InjectError("main executable truncated inside its load commands")
    macho = MachO(bytes(prefix), "main executable")

    existing = macho.protube_commands()
    if len(existing) > 1:
        raise InjectError(
            "executable already has %d ProTubeEQ load commands; refusing to "
            "touch it" % len(existing))
    if existing:
        off, cmd, cmdsize, path = existing[0]
        if cmd == cmd_type and path == DYLIB_PATH:
            return bytes(prefix[:macho.cmds_end]), \
                "existing %s for %s kept as-is" % (DYLIB_LOAD_COMMANDS[cmd], path)
        replacement = make_dylib_command(cmd_type, cmdsize=cmdsize)
        prefix[off:off + cmdsize] = replacement
        return bytes(prefix[:macho.cmds_end]), \
            "rewrote existing load command (%s %r -> %s %r) in place" % (
                DYLIB_LOAD_COMMANDS.get(cmd, hex(cmd)), path,
                DYLIB_LOAD_COMMANDS[cmd_type], DYLIB_PATH)

    if macho.first_section_offset is None:
        raise InjectError(
            "no sections found in LC_SEGMENT_64 commands; cannot verify "
            "header padding, refusing to append a load command")
    available = macho.first_section_offset - macho.cmds_end
    if available < len(new_cmd):
        raise InjectError(
            "not enough header padding to append a load command: need %d "
            "bytes, only %d between end of load commands (%d) and first "
            "section offset (%d). This IPA cannot be injected this way."
            % (len(new_cmd), available, macho.cmds_end,
               macho.first_section_offset))
    padding = bytes(prefix[macho.cmds_end:macho.cmds_end + len(new_cmd)])
    if len(padding) < len(new_cmd):
        raise InjectError("main executable truncated in its header padding")
    if any(padding):
        raise InjectError(
            "header padding after load commands is not zero (%s...); "
            "refusing to overwrite it" % padding[:16].hex())
    prefix[macho.cmds_end:macho.cmds_end + len(new_cmd)] = new_cmd
    struct.pack_into("<I", prefix, 16, macho.ncmds + 1)                    # ncmds
    struct.pack_into("<I", prefix, 20, macho.sizeofcmds + len(new_cmd))    # sizeofcmds
    return bytes(prefix[:macho.cmds_end + len(new_cmd)]), \
        "appended %s for %s (%d bytes; %d bytes of header padding, %d left)" % (
            DYLIB_LOAD_COMMANDS[cmd_type], DYLIB_PATH, len(new_cmd),
            available, available - len(new_cmd))


def copy_entry(zin, info, zout, patched_prefix=None):
    """Stream one entry from zin to zout, optionally replacing its prefix."""
    zinfo = zipfile.ZipInfo(info.filename, date_time=info.date_time)
    zinfo.create_system = info.create_system
    zinfo.external_attr = info.external_attr
    zinfo.internal_attr = info.internal_attr
    if info.is_dir():
        zinfo.compress_type = zipfile.ZIP_STORED
        zout.writestr(zinfo, b"")
        return
    zinfo.compress_type = zipfile.ZIP_DEFLATED
    with zin.open(info, "r") as src, zout.open(zinfo, "w") as dst:
        if patched_prefix is not None:
            dst.write(patched_prefix)
            skip = len(patched_prefix)
            while skip > 0:
                chunk = src.read(min(CHUNK, skip))
                if not chunk:
                    raise InjectError(
                        "executable shorter than its patched header prefix")
                skip -= len(chunk)
        shutil.copyfileobj(src, dst, CHUNK)


def write_dylib_entry(zout, entry_name, dylib_path):
    zinfo = zipfile.ZipInfo(entry_name)
    zinfo.create_system = 3  # Unix
    zinfo.external_attr = 0o755 << 16
    zinfo.compress_type = zipfile.ZIP_DEFLATED
    with open(dylib_path, "rb") as src, zout.open(zinfo, "w") as dst:
        shutil.copyfileobj(src, dst, CHUNK)


def verify_output(path, exe_entry, dylib_entry, dylib_size, weak):
    cmd_type = LC_LOAD_WEAK_DYLIB if weak else LC_LOAD_DYLIB
    with zipfile.ZipFile(path, "r") as zf:
        bad = zf.testzip()
        if bad is not None:
            raise InjectError("output zip is corrupt at entry %r" % bad)
        names = zf.namelist()
        if dylib_entry not in names:
            raise InjectError("verification: %s missing from output" % dylib_entry)
        got_size = zf.getinfo(dylib_entry).file_size
        if got_size != dylib_size:
            raise InjectError(
                "verification: dylib entry is %d bytes, expected %d"
                % (got_size, dylib_size))
        exe_info = zf.getinfo(exe_entry)
        header = read_prefix(zf, exe_info, HEADER_SIZE)
        sizeofcmds = struct.unpack_from("<I", header, 20)[0]
        prefix = read_prefix(zf, exe_info, HEADER_SIZE + sizeofcmds)
        macho = MachO(prefix, "output executable")
    print("Load commands in output executable (%d):" % macho.ncmds)
    for off, cmd, cmdsize, path in macho.commands:
        label = DYLIB_LOAD_COMMANDS.get(cmd)
        if label:
            print("  @%-6d %-20s %s" % (off, label, path))
        elif cmd == LC_SEGMENT_64:
            print("  @%-6d LC_SEGMENT_64" % off)
        else:
            print("  @%-6d 0x%08x" % (off, cmd))
    found = [c for c in macho.protube_commands()
             if c[1] == cmd_type and c[3] == DYLIB_PATH]
    if len(found) != 1:
        raise InjectError(
            "verification: expected exactly one %s for %s, found %d"
            % (DYLIB_LOAD_COMMANDS[cmd_type], DYLIB_PATH, len(found)))
    print("Verified: exactly one %s -> %s" % (DYLIB_LOAD_COMMANDS[cmd_type],
                                              DYLIB_PATH))


def sha256_of(path):
    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(CHUNK), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Inject %s into an IPA (output still needs re-signing)."
                    % DYLIB_NAME)
    parser.add_argument("base_ipa", help="input .ipa (never modified)")
    parser.add_argument("dylib", help="path to %s to embed" % DYLIB_NAME)
    parser.add_argument("output_ipa", help="output .ipa to write")
    parser.add_argument("--weak", action="store_true",
                        help="use LC_LOAD_WEAK_DYLIB instead of LC_LOAD_DYLIB "
                             "(app still launches if the dylib fails to load)")
    args = parser.parse_args(argv)

    for label, path in (("base IPA", args.base_ipa), ("dylib", args.dylib)):
        if not os.path.isfile(path):
            raise InjectError("%s not found: %s" % (label, path))
    if os.path.abspath(args.base_ipa) == os.path.abspath(args.output_ipa):
        raise InjectError("output IPA must differ from base IPA "
                          "(the base is never modified)")
    dylib_size = os.path.getsize(args.dylib)
    if dylib_size == 0:
        raise InjectError("dylib is empty: %s" % args.dylib)
    with open(args.dylib, "rb") as fh:
        magic = fh.read(4)
    if magic not in (struct.pack("<I", MH_MAGIC_64),
                     struct.pack(">I", FAT_MAGIC)):
        print("warning: %s does not start with a Mach-O magic; embedding "
              "it anyway" % args.dylib, file=sys.stderr)

    try:
        zin = zipfile.ZipFile(args.base_ipa, "r")
    except zipfile.BadZipFile as exc:
        raise InjectError("base IPA is not a valid zip/IPA: %s" % exc)

    with zin:
        app_prefix, exe_entry = find_app(zin)
        dylib_entry = app_prefix + "Frameworks/" + DYLIB_NAME
        exe_info = zin.getinfo(exe_entry)
        patched_prefix, action = patch_executable(zin, exe_info, args.weak)
        print("App bundle:      %s" % app_prefix)
        print("Main executable: %s (%d bytes)" % (exe_entry, exe_info.file_size))
        print("Load command:    %s" % action)
        print("Dylib entry:     %s (%d bytes%s)"
              % (dylib_entry, dylib_size,
                 ", replacing existing copy"
                 if dylib_entry in zin.namelist() else ""))

        # Preserve original order, but keep Payload/ entries first.
        infos = [i for i in zin.infolist() if i.filename != dylib_entry]
        infos.sort(key=lambda i: 0 if i.filename.startswith("Payload/") else 1)
        try:
            with zipfile.ZipFile(args.output_ipa, "w",
                                 zipfile.ZIP_DEFLATED) as zout:
                for info in infos:
                    copy_entry(zin, info, zout,
                               patched_prefix if info.filename == exe_entry
                               else None)
                    if info.filename == exe_entry:
                        write_dylib_entry(zout, dylib_entry, args.dylib)
        except BaseException:
            # Never leave a half-written IPA behind.
            try:
                os.unlink(args.output_ipa)
            except OSError:
                pass
            raise

    verify_output(args.output_ipa, exe_entry, dylib_entry, dylib_size, args.weak)
    print("Output:          %s (%d bytes)"
          % (args.output_ipa, os.path.getsize(args.output_ipa)))
    print("SHA-256:         %s" % sha256_of(args.output_ipa))
    print("Note: output is unsigned; re-sign it (e.g. via iLoader) before "
          "installing.")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except InjectError as exc:
        print("error: %s" % exc, file=sys.stderr)
        sys.exit(1)
