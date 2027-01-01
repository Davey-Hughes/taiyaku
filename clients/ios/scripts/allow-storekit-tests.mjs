#!/usr/bin/env node
// Lets a StoreKit test session work from a UI test on the simulator.
//
// The simulator's StoreKit takes test settings only from an app that claims `get-task-allow`. A simulator app claims it
// in a section of its executable, __TEXT,__entitlements, because macOS refuses to start one that claims it in its
// signature. Xcode copies the runner of a UI test ready made, without that section, and has no setting that adds it.
//
// usage: allow-storekit-tests.mjs <runner app>
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import { basename, join } from "node:path";

// The app's own claims, so that StoreKit takes both or neither.
const ENTITLEMENTS = readFileSync(new URL("../StoreTests/StoreTest.entitlements", import.meta.url));

// The layouts are those of <mach-o/fat.h> and <mach-o/loader.h>.
const FAT_MAGIC = 0xcafebabe;
const MACHO_64_MAGIC = 0xfeedfacf;
const LC_SEGMENT_64 = 0x19;
const LC_SOURCE_VERSION = 0x2a;
const MACHO_HEADER = 32;
const SEGMENT_HEADER = 72;
const SECTION_HEADER = 80;
const SIGNATURE_COMMAND = 16;

const nameAt = (image, at) => image.toString("latin1", at, at + 16).replace(/\0.*$/s, "");

/** A command that nothing reads while the program runs. Without it the section's header and the signature both fit. */
function dropSourceVersion(image) {
  const commandCount = image.readUInt32LE(16);
  const commandsEnd = MACHO_HEADER + image.readUInt32LE(20);
  for (let at = MACHO_HEADER, size; at < commandsEnd; at += size) {
    size = image.readUInt32LE(at + 4);
    if (image.readUInt32LE(at) !== LC_SOURCE_VERSION) continue;
    image.copy(image, at, at + size, commandsEnd);
    image.fill(0, commandsEnd - size, commandsEnd);
    image.writeUInt32LE(commandCount - 1, 16);
    image.writeUInt32LE(commandsEnd - size - MACHO_HEADER, 20);
    return;
  }
}

/** Replaces a section that an earlier build added, because Xcode copies the runner once only. */
function addToSlice(image) {
  if (image.readUInt32LE(0) !== MACHO_64_MAGIC) throw new Error("not a 64-bit Mach-O executable");
  dropSourceVersion(image);
  const commandCount = image.readUInt32LE(16);
  const commandsEnd = MACHO_HEADER + image.readUInt32LE(20);
  let text = MACHO_HEADER;
  for (let seen = 0; ; seen += 1, text += image.readUInt32LE(text + 4)) {
    if (seen === commandCount) throw new Error("the executable has no __TEXT segment");
    if (image.readUInt32LE(text) === LC_SEGMENT_64 && nameAt(image, text + 8) === "__TEXT") break;
  }
  const textAddress = image.readBigUInt64LE(text + 24);
  const textStart = Number(image.readBigUInt64LE(text + 40));
  const textEnd = textStart + Number(image.readBigUInt64LE(text + 48));
  const sectionCount = image.readUInt32LE(text + 64);
  const newHeader = text + SEGMENT_HEADER + sectionCount * SECTION_HEADER;

  let oldHeader;
  let contentStart = textEnd;
  let contentEnd = commandsEnd;
  for (let at = text + SEGMENT_HEADER; at < newHeader; at += SECTION_HEADER) {
    const start = image.readUInt32LE(at + 48);
    const end = start + Number(image.readBigUInt64LE(at + 40));
    if (nameAt(image, at) === "__entitlements") {
      oldHeader = at;
      image.fill(0, start, end);
      continue;
    }
    contentStart = Math.min(contentStart, start);
    contentEnd = Math.max(contentEnd, end);
  }
  const room = image.subarray(contentEnd, contentEnd + ENTITLEMENTS.length);
  // codesign does not look whether its command runs into the code behind the headers.
  const headersEnd = commandsEnd + (oldHeader ? 0 : SECTION_HEADER) + SIGNATURE_COMMAND;
  if (headersEnd > contentStart || contentEnd + ENTITLEMENTS.length > textEnd || room.some(Boolean)) {
    throw new Error("the executable has no room for another section");
  }

  const header = oldHeader ?? newHeader;
  if (!oldHeader) {
    image.copy(image, newHeader + SECTION_HEADER, newHeader, commandsEnd);
    image.writeUInt32LE(image.readUInt32LE(20) + SECTION_HEADER, 20);
    image.writeUInt32LE(image.readUInt32LE(text + 4) + SECTION_HEADER, text + 4);
    image.writeUInt32LE(sectionCount + 1, text + 64);
  }
  image.fill(0, header, header + SECTION_HEADER);
  image.write("__entitlements", header, "latin1");
  image.write("__TEXT", header + 16, "latin1");
  image.writeBigUInt64LE(textAddress + BigInt(contentEnd - textStart), header + 32);
  image.writeBigUInt64LE(BigInt(ENTITLEMENTS.length), header + 40);
  image.writeUInt32LE(contentEnd, header + 48);
  ENTITLEMENTS.copy(image, contentEnd);
}

/** Adds the section to each architecture of the executable. */
function addToImage(image) {
  if (image.readUInt32BE(0) !== FAT_MAGIC) {
    addToSlice(image);
    return;
  }
  for (let entry = 8; entry < 8 + image.readUInt32BE(4) * 20; entry += 20) {
    const start = image.readUInt32BE(entry + 8);
    addToSlice(image.subarray(start, start + image.readUInt32BE(entry + 12)));
  }
}

const [app] = process.argv.slice(2);
if (!app) {
  console.error("usage: allow-storekit-tests.mjs <runner app>");
  process.exit(2);
}
const executable = join(app, basename(app, ".app"));
const codesign = (...args) => execFileSync("/usr/bin/codesign", args);
// The signature is made anew below, and its load command must not count twice for the room there is.
codesign("--remove-signature", executable);
const image = readFileSync(executable);
addToImage(image);
writeFileSync(executable, image);
codesign("--force", "--sign", "-", app);
