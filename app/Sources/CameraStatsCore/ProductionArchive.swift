import Foundation

/// One explicit production with ordered day reports and content-addressed shared files.
public enum ProductionArchive {
    public static let maximumSnapshotBytes:UInt64=64*1024*1024
    public struct Day:Codable,Equatable,Identifiable {public var id:String;public var report:ProjectArchive.Manifest}
    public struct Manifest:Codable,Equatable {
        public var format="org.squidproductions.camreport"
        public var schema=3
        public var scope="complete-production"
        public var packageID=UUID().uuidString
        public var productionID:String
        public var activeDayID:String
        public var days:[Day]
        public var blobs:[ProjectArchive.Blob]
    }
    public struct Input {
        public var id:String;public var snapshot:ProjectArchive.Snapshot;public var resources:URL
        public init(id:String,snapshot:ProjectArchive.Snapshot,resources:URL) {self.id=id;self.snapshot=snapshot;self.resources=resources}
    }
    public struct Prepared:Identifiable {
        public let id=UUID();public var folder:URL;public var manifest:Manifest;public var days:[ProjectArchive.Prepared]
        public var activeIndex:Int {manifest.days.firstIndex{$0.id==manifest.activeDayID}!}
        public var report:Report {days[activeIndex].report}
        public var totalBytes:UInt64 {manifest.blobs.reduce(0){$0+$1.size}}
        public static func single(_ old:ProjectArchive.Prepared)->Self {
            let id=old.report.id
            return Self(folder:old.folder,manifest:Manifest(productionID:id,activeDayID:id,days:[Day(id:id,report:old.manifest)],blobs:old.manifest.blobs),days:[old])
        }
    }
    static func validate(_ manifest:Manifest)throws {
        guard manifest.format=="org.squidproductions.camreport",manifest.schema==3,manifest.scope=="complete-production",UUID(uuidString:manifest.packageID) != nil,UUID(uuidString:manifest.productionID) != nil,
              !manifest.days.isEmpty,manifest.days.count<=1000,Set(manifest.days.map(\.id)).count==manifest.days.count,manifest.days.contains(where:{$0.id==manifest.activeDayID}) else {throw ReportError.invalid("Invalid production identity, active day or duplicate/unsupported days.")}
        var references:[String:UInt64]=[:]
        for day in manifest.days {
            let m=day.report
            guard UUID(uuidString:day.id) != nil,m.format=="org.squidproductions.camreport",m.schema==2,m.scope=="complete-open-report",UUID(uuidString:m.packageID) != nil,m.device.utf8.count<=1024 else {throw ReportError.invalid("Invalid shooting-day archive metadata.")}
            try ProjectArchive.validate(m.state)
            var needed=Set(m.state.resources.map(\.sha256));needed.insert(m.current);if let previous=m.previous {needed.insert(previous)}
            guard Set(m.blobs.map(\.sha256)).count==m.blobs.count,needed==Set(m.blobs.map(\.sha256)) else {throw ReportError.invalid("Missing or unreferenced shooting-day payloads.")}
            for blob in m.blobs {
                guard ProjectArchive.validHash(blob.sha256),blob.size<=ProjectZIP.maximumBytes,references[blob.sha256]==nil || references[blob.sha256]==blob.size else {throw ReportError.invalid("Invalid or inconsistent production payload size.")}
                references[blob.sha256]=blob.size
            }
            for file in m.state.resources {guard references[file.sha256]==file.size else {throw ReportError.invalid("File metadata disagrees with payload size.")}}
        }
        let snapshots=manifest.days.flatMap{[$0.report.current]+($0.report.previous.map{[$0]} ?? [])}
        var snapshotBytes:UInt64=0
        for hash in snapshots {guard let size=references[hash],size<=UInt64(Exchange.limit) else {throw ReportError.invalid("Oversized report snapshot.")};snapshotBytes=try ProjectZIP.add(snapshotBytes,size)}
        guard snapshotBytes<=maximumSnapshotBytes else {throw ReportError.invalid("Production report snapshots exceed the 64 MiB memory limit. Export days separately; no data was omitted.")}
        guard manifest.blobs.count<ProjectZIP.maximumEntries,Set(manifest.blobs.map(\.sha256)).count==manifest.blobs.count,Dictionary(uniqueKeysWithValues:manifest.blobs.map{($0.sha256,$0.size)})==references else {throw ReportError.invalid("Missing, duplicate or unrelated production payloads.")}
    }
    public static func write(productionID:String,activeDayID:String,days:[Input],device:String,to destination:URL)throws {
        let fm=FileManager.default,parent=destination.deletingLastPathComponent(),work=parent.appendingPathComponent(".production-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:work,withIntermediateDirectories:false);defer{try? fm.removeItem(at:work)}
        var all:[String:ProjectZIP.Input]=[:],members:[Day]=[]
        for day in days {
            let staged=try ProjectArchive.stage(day.snapshot,resources:day.resources,device:device,work:work)
            members.append(Day(id:day.id,report:staged.manifest))
            for (hash,input) in staged.inputs {if let old=all[hash] {guard old.fingerprint==input.fingerprint else {throw ReportError.invalid("Inconsistent shared file content.")}} else {all[hash]=input}}
        }
        let manifest=Manifest(productionID:productionID,activeDayID:activeDayID,days:members,blobs:all.values.map{ProjectArchive.Blob(sha256:$0.fingerprint.sha256,size:$0.fingerprint.size)}.sorted{$0.sha256<$1.sha256})
        try validate(manifest)
        let bytes=try Exchange.encoder().encode(manifest);guard bytes.count<=ProjectArchive.metadataLimit else {throw ReportError.invalid("Production metadata exceeds 8 MiB.")}
        let metadata=work.appendingPathComponent("manifest.json");try bytes.write(to:metadata,options:.atomic)
        let inputs=[ProjectZIP.Input(name:"manifest.json",url:metadata,fingerprint:try ProjectZIP.fingerprint(metadata))]+all.values.sorted{$0.name<$1.name}
        var total:UInt64=98;for i in inputs {total=try ProjectZIP.add(total,try ProjectZIP.add(i.fingerprint.size,UInt64(128+i.name.utf8.count*2)))}
        try ProjectArchive.checkSpace(at:parent,bytes:total);try ProjectZIP.write(inputs,to:destination)
    }
    public static func read(_ archive:URL,to folder:URL)throws->Prepared {
        let fm=FileManager.default;guard !fm.fileExists(atPath:folder.path) else {throw ReportError.invalid("Import needs a fresh staging folder.")}
        let index=try ProjectZIP.index(archive)
        guard let metadata=index["manifest.json"] else {throw ReportError.invalid("Production manifest is missing.")}
        let data=try ProjectZIP.data(metadata,from:archive,limit:ProjectArchive.metadataLimit)
        let header=try JSONSerialization.jsonObject(with:data) as? [String:Any]
        if header?["schema"] as? Int==2 {return .single(try ProjectArchive.read(archive,to:folder))}
        let manifest=try JSONDecoder().decode(Manifest.self,from:data);try validate(manifest)
        guard (try JSONSerialization.jsonObject(with:data) as? NSDictionary)==(try JSONSerialization.jsonObject(with:Exchange.encoder().encode(manifest)) as? NSDictionary),index.count==manifest.blobs.count+1 else {throw ReportError.invalid("Unsupported fields or unrelated production ZIP members; nothing imported.")}
        var total:UInt64=0
        for blob in manifest.blobs {guard let e=index["payloads/"+blob.sha256],e.fingerprint.size==blob.size else {throw ReportError.invalid("Missing production file or incorrect size.")};total=try ProjectZIP.add(total,blob.size)}
        try ProjectArchive.checkSpace(at:folder.deletingLastPathComponent(),bytes:total);try fm.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        var finished=false;defer{if !finished {try? fm.removeItem(at:folder)}}
        for blob in manifest.blobs {try ProjectZIP.copy(index["payloads/"+blob.sha256]!,from:archive,to:ProjectArchive.blobURL(folder,blob.sha256),expectedSHA256:blob.sha256)}
        let days=try manifest.days.map{try ProjectArchive.assemble($0.report,folder:folder)}
        finished=true;return Prepared(folder:folder,manifest:manifest,days:days)
    }
}

public enum ProjectZIPFingerprint {
    @discardableResult public static func verify(_ url:URL,sha256:String,size:UInt64)throws->Bool {
        let fingerprint=try ProjectZIP.fingerprint(url)
        guard fingerprint.sha256==sha256,fingerprint.size==size else {throw ReportError.invalid("A staged production file changed; nothing was imported.")};return true
    }
}
