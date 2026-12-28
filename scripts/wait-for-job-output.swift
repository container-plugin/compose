import Darwin
import Foundation

guard CommandLine.arguments.count >= 3 else { exit(2) }
let directory = CommandLine.arguments[1]
let names = CommandLine.arguments.dropFirst(2)
let fd = open(directory, O_EVTONLY)
guard fd >= 0 else { exit(1) }
let changed = DispatchSemaphore(value: 0)
let listener = DispatchSource.makeFileSystemObjectSource(
  fileDescriptor: fd, eventMask: .write, queue: .global())
listener.setEventHandler { changed.signal() }
listener.resume()
let deadline = DispatchTime.now() + 80
while !names.allSatisfy({ FileManager.default.fileExists(atPath: directory + "/" + $0) }) {
  if changed.wait(timeout: deadline) == .timedOut { exit(1) }
}
