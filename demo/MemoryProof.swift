import Foundation
import TinyBrainCore

@main enum Demo {
    static func main() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let meeting = home.appendingPathComponent("Meetings/demo")
        try FileManager.default.createDirectory(at: meeting, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let manifest = #"{"session":{"id":"demo","startedAt":"2026-01-01T10:00:00Z","endedAt":"2026-01-01T10:05:00Z"}}"#
        try manifest.write(to:meeting.appendingPathComponent("manifest.json"),atomically:true,encoding:.utf8)
        let texts = ["When can we share the Caravela prototype?", "Friday. I’ll send the build before lunch.", "I’ll add the release notes to the project."]
        let rows = try texts.enumerated().map { i,text in
            let lane:Lane = i == 1 ? .system : .mic
            let turn = MeetingSegment(segmentID:MeetingSegment.id(meetingID:"demo",lane:lane,ordinal:i),meetingID:"demo",speakerID:i == 1 ? "Speaker 1" : "You",profileID:nil,startMs:12000+i*5000,endMs:16000+i*5000,text:text,textEdited:nil,language:"en",sttConfidence:nil,diarizationConfidence:nil,isPartial:false,lane:lane,chunkIndex:0)
            return String(decoding:try JSONEncoder().encode(turn),as:UTF8.self)
        }
        try rows.joined(separator:"\n").write(to:meeting.appendingPathComponent("segments.jsonl"),atomically:true,encoding:.utf8)
        let batch = TinyVoiceBridge.load(root:home,glossaryURL:home.appendingPathComponent("missing.json"))
        precondition(batch.records.count==1 && batch.issues.isEmpty)
        let store = try BrainStore(url:home.appendingPathComponent("test.sqlite"))
        _ = try store.ingest(batch)
        let matches = try store.search("Caravela",kind:.meeting)
        precondition(matches.count==1 && matches[0].record.body.contains("[00:00:17.000] Speaker 1 [system]: Friday"))
        let control = try store.search("Friday",kind:.meeting)
        let absent = try store.search("Monday",kind:.meeting)
        precondition(control.count==1 && absent.isEmpty)
        print("Caravela: 1 meeting, Friday: 1, Monday: 0")
        print(matches[0].record.body)
    }
}
