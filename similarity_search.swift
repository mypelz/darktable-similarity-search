/*
    similarity_search - compares photos with Apple Vision feature prints
    Copyright (C) 2026 Christoph Pelz

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation; either version 3 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with this program.  If not, see <http://www.gnu.org/licenses/>.
*/
// Helper of similarity_search.lua. Only reads photos.
// Build: swiftc -O similarity_search.swift -o similarity_search
// Usage: similarity_search in.tsv out.txt threshold seconds store [photo]
//   in.tsv: path <tab> capture time in seconds, sorted by folder and time
//   out.txt: one group per line, as line numbers of in.tsv (from 1)
//   store: file that keeps the feature prints, so that each photo is read only once; safe to delete
//   photo: list the photos most similar to this one instead: "line number <tab> distance", nearest first
//   stdout: one dot per photo, so its size is the progress
// Exit codes: 2 bad arguments, 3 cannot write result, 4 cannot open store, 5 photo not readable, 6 macOS too old
import Accelerate
import Foundation
import ImageIO
import Vision

// The distances of older Vision models are on another scale, the thresholds would not fit
guard #available(macOS 14, *) else { exit(6) }
let revision = VNGenerateImageFeaturePrintRequestRevision2

// Never download files that exist only in the cloud (iCloud Drive, Dropbox, ...): reading them fails instead
setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)

// Fuji RAWs hold a JPEG preview; bytes 84-91 of the file give its offset and length
@Sendable func rafPreview(_ path: String) -> CGImageSource? {
  guard let h = FileHandle(forReadingAtPath: path) else { return nil }
  defer { try? h.close() }
  guard let d = try? h.read(upToCount: 100), d.count == 100 else { return nil }
  func be32(_ o: Int) -> Int { d[o..<o + 4].reduce(0) { $0 << 8 | Int($1) } }
  guard (try? h.seek(toOffset: UInt64(be32(84)))) != nil,
        let jpeg = try? h.read(upToCount: be32(88)) else { return nil }
  return CGImageSourceCreateWithData(jpeg as CFData, nil)
}

@Sendable func thumbnail(_ source: CGImageSource, isRaw: Bool) -> CGImage? {
  func create(_ how: CFString) -> CGImage? {
    CGImageSourceCreateThumbnailAtIndex(source, 0, [how: true, kCGImageSourceThumbnailMaxPixelSize: 2048] as CFDictionary)
  }
  // The preview embedded in a RAW is much faster than developing it, but some cameras store only a tiny one
  if isRaw, let preview = create(kCGImageSourceCreateThumbnailFromImageIfAbsent), max(preview.width, preview.height) >= 512 {
    return preview
  }
  return create(kCGImageSourceCreateThumbnailFromImageAlways)
}

@Sendable func featurePrint(_ path: String) -> [Float]? {
  let type = (path as NSString).pathExtension.lowercased()
  let isRaw = !["raf", "jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "webp", "avif"].contains(type)
  guard let source = type == "raf" ? rafPreview(path) : CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
        let image = thumbnail(source, isRaw: isRaw) else { return nil }
  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
  let orientation = CGImagePropertyOrientation(rawValue: (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1) ?? .up
  let request = VNGenerateImageFeaturePrintRequest()
  request.revision = revision
  guard (try? VNImageRequestHandler(cgImage: image, orientation: orientation).perform([request])) != nil,
        let r = request.results?.first, r.elementType == .float else { return nil }
  return r.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}

let args = CommandLine.arguments
guard args.count > 5, let text = try? String(contentsOfFile: args[1], encoding: .utf8),
      let threshold = Float(args[3]), let window = Double(args[4]) else { exit(2) }
let photos = text.split(separator: "\n").map { line -> (path: String, folder: String, t: Double) in
  let c = line.split(separator: "\t").map(String.init)
  return (c[0], (c[0] as NSString).deletingLastPathComponent, Double(c.last!) ?? 0)
}
let query = args.count > 6 ? args[6] : nil

// store: records of key length, number of floats (UInt32 each), key, floats. New records are appended.
var stored = [String: [Float]]()
if !FileManager.default.fileExists(atPath: args[5]) { FileManager.default.createFile(atPath: args[5], contents: nil) }
guard let data = FileManager.default.contents(atPath: args[5]), let store = FileHandle(forUpdatingAtPath: args[5]) else { exit(4) }
var good = 0
data.withUnsafeBytes { b in
  while good + 8 <= b.count {
    let k = Int(b.loadUnaligned(fromByteOffset: good, as: UInt32.self)), n = Int(b.loadUnaligned(fromByteOffset: good + 4, as: UInt32.self))
    let end = good + 8 + k + 4 * n
    if end > b.count { break }
    let key = String(decoding: b[(good + 8)..<(good + 8 + k)], as: UTF8.self)
    stored[key] = [Float](unsafeUninitializedCapacity: n) { p, c in
      UnsafeMutableRawBufferPointer(p).copyMemory(from: UnsafeRawBufferPointer(rebasing: b[(good + 8 + k)..<end])); c = n }
    good = end
  }
}
guard (try? store.truncate(atOffset: UInt64(good))) != nil else { exit(4) }  // drops a record cut off by a crash

// a changed file gets a new key, a missing file (drive not connected) none
@Sendable func storeKey(_ path: String) -> String? {
  var s = stat()
  return stat(path, &s) == 0 ? "\(revision)|\(s.st_size)|\(s.st_mtimespec.tv_sec)|\(path)" : nil
}
@Sendable func record(_ key: String, _ f: [Float]) -> Data {
  let k = Data(key.utf8)
  return withUnsafeBytes(of: UInt32(k.count)) { Data($0) } + withUnsafeBytes(of: UInt32(f.count)) { Data($0) } + k + f.withUnsafeBytes { Data($0) }
}

var prints = [[Float]?](repeating: nil, count: photos.count)
let lock = NSLock(), queue = OperationQueue()
queue.maxConcurrentOperationCount = 5
for (i, p) in photos.enumerated() {
  queue.addOperation { autoreleasepool {
    let key = storeKey(p.path)
    let old = key.flatMap { stored[$0] }
    let f = old ?? (key == nil ? nil : featurePrint(p.path))
    lock.lock(); prints[i] = f
    if old == nil, let f, let key { try? store.write(contentsOf: record(key, f)) }
    FileHandle.standardOutput.write(Data([46])); lock.unlock()
  } }
}
queue.waitUntilAllOperationsAreFinished()

func finish(_ lines: [String]) -> Never {
  do { try lines.joined(separator: "\n").write(toFile: args[2], atomically: true, encoding: .utf8) } catch { exit(3) }
  exit(0)
}

if let query {
  let perFolder = 4, most = 24  // one long concert must not fill the result; darktable's filter panel fails above about 28 names
  guard let q = photos.firstIndex(where: { $0.path == query }), let f = prints[q] else { exit(5) }
  let near = photos.indices.filter { $0 != q && prints[$0]?.count == f.count }
    .map { ($0, vDSP.distanceSquared(prints[$0]!, f).squareRoot()) }.sorted { $0.1 < $1.1 }
  var used = [String: Int](), lines = [String]()
  for (i, d) in near where lines.count < most && d <= threshold && used[photos[i].folder, default: 0] < perFolder {
    used[photos[i].folder, default: 0] += 1
    lines.append("\(i + 1)\t\(d)")
  }
  finish(lines)
}

// a photo joins the first group whose first photo is similar and close enough in time
var groups = [[Int]]()
var start = 0  // first group that can still be in the time window
for (i, p) in photos.enumerated() {
  guard let f = prints[i] else { continue }
  while start < groups.count, photos[groups[start][0]].folder != p.folder || p.t - photos[groups[start][0]].t > window { start += 1 }
  if let g = (start..<groups.count).first(where: {
    let a = prints[groups[$0][0]]!
    return a.count == f.count && vDSP.distanceSquared(a, f) <= threshold * threshold
  }) { groups[g].append(i) } else { groups.append([i]) }
}
finish(groups.filter { $0.count > 1 }.map { $0.map { String($0 + 1) }.joined(separator: " ") })
