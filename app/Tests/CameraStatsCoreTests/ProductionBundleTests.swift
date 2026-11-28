import Foundation
import XCTest
import CSQLite
@testable import CameraStatsCore
@testable import CameraStats

final class ProductionBundleTests:XCTestCase {
    func root()throws->URL {let u=FileManager.default.temporaryDirectory.appendingPathComponent("ShotReporterTest-production-"+UUID().uuidString);try FileManager.default.createDirectory(at:u,withIntermediateDirectories:true);addTeardownBlock{try? FileManager.default.removeItem(at:u)};return u}
    @MainActor func fixture(_ root:URL,now:@escaping ()->Date=Date.init)async throws->(Store,UserDefaults,[Repository.ProductionDay],String) {
        let suite="ShotReporterTest-"+UUID().uuidString,prefs=UserDefaults(suiteName:suite)!;addTeardownBlock{prefs.removePersistentDomain(forName:suite)}
        prefs.set("Dark",forKey:"theme");prefs.set("Full",forKey:"detail")
        let store=Store(root:root,preferences:prefs,preferencesDomain:suite,now:now);var a=Report.fullHandoffFixture();a.values["day"]="1";store.open(a);store.change{$0.values["director"]="Day one crew"};let first=store.slot
        let file=root.appendingPathComponent("same-name.txt");try Data("Day 1 binary\0 🎬".utf8).write(to:file);await store.addProjectFiles([file],kind:"attachment")
        let shared=root.appendingPathComponent("Shared reference.pdf");try Data("shared bytes across both days".utf8).write(to:shared);await store.addProjectFiles([shared],kind:"attachment")
        let recovery=root.appendingPathComponent("independent-recovery.camreport");try Exchange.export(Report(),device:"Day 1 independent QA").write(to:recovery);await store.addProjectFiles([recovery],kind:"recovery")
        let media=root.appendingPathComponent("Take.mov");try Data(repeating:37,count:2048).write(to:media);await store.addProjectFiles([media],kind:"media")
        await store.startNewDay(try store.newDayRequest());XCTAssertNil(store.error)
        store.change{$0.values["director"]="Day two crew";_=$0.next(scene:"DAY2",device:"QA");$0.entries[0].values["remarks"]="Only day two"}
        try Data("Different day 2 binary\0 🎥".utf8).write(to:file);await store.addProjectFiles([file],kind:"attachment")
        try Exchange.export(Report(),device:"Day 2 independent QA").write(to:recovery);await store.addProjectFiles([recovery],kind:"recovery")
        store.open(a);let unrelated=store.slot
        store.select(first)
        let repo=try Repository(url:root.appendingPathComponent("reports.sqlite3")),snapshots=try repo.productionSnapshot(first)
        return (store,prefs,snapshots,unrelated)
    }
    @MainActor func testTwoDaysThroughStoreEntryPointsPreserveEveryByteAndImportSeparately()async throws {
        let root=try root(),(phone,prefs,before,unrelated)=try await fixture(root)
        XCTAssertEqual(before.count,2);XCTAssertEqual(before.map{$0.membership.ordinal},[0,1])
        let exported=await phone.prepareProjectExport();let output=try XCTUnwrap(exported),prepared=try ProductionArchive.read(output,to:root.appendingPathComponent("verify"))
        XCTAssertEqual(prepared.days.count,2);XCTAssertEqual(prepared.manifest.days.map(\.id),before.map{$0.membership.dayID});XCTAssertEqual(prepared.manifest.productionID,before[0].membership.productionID)
        for (i,d) in prepared.days.enumerated() {
            XCTAssertEqual(d.snapshot.current,before[i].snapshot.current);XCTAssertEqual(d.snapshot.previous,before[i].snapshot.previous)
            for resource in before[i].snapshot.state.resources {XCTAssertTrue(d.snapshot.state.resources.contains(resource));XCTAssertEqual(try Data(contentsOf:ProjectArchive.blobURL(prepared.folder,resource.sha256)),try Data(contentsOf:ProjectArchive.blobURL(root.appendingPathComponent("ProjectFiles/"+before[i].slot),resource.sha256)))}
            XCTAssertEqual(d.snapshot.state.preferenceSnapshots,before[i].snapshot.state.preferenceSnapshots)
        }
        XCTAssertEqual(prepared.days[0].snapshot.state.resources.filter{$0.name=="Shared reference.pdf"}.map(\.sha256),prepared.days[1].snapshot.state.resources.filter{$0.name=="Shared reference.pdf"}.map(\.sha256))
        XCTAssertEqual(Set(prepared.days[1].snapshot.state.resources.filter{$0.name=="same-name.txt"}.map(\.sha256)).count,2)
        let allHashes=prepared.manifest.days.flatMap{$0.report.blobs.map(\.sha256)};XCTAssertLessThan(prepared.manifest.blobs.count,allHashes.count)
        let mac=Store(root:root.appendingPathComponent("Mac"),preferences:prefs);mac.open(Report());let old=mac.slot,repo=try Repository(url:mac.root.appendingPathComponent("reports.sqlite3")),oldSnapshot=try repo.projectSnapshot(old)
        let incoming=try await mac.prepareProjectImport(output);try await mac.acceptProduction(incoming,applyPreferences:false)
        let firstImport=try repo.productionSnapshot(mac.slot);XCTAssertEqual(firstImport.count,2);XCTAssertEqual(firstImport.map{$0.snapshot},prepared.days.map(\.snapshot));XCTAssertEqual(try repo.projectSnapshot(old),oldSnapshot);XCTAssertEqual(mac.documents.count,3)
        let again=try await mac.prepareProjectImport(output);try await mac.acceptProduction(again,applyPreferences:true)
        let secondImport=try repo.productionSnapshot(mac.slot);XCTAssertNotEqual(firstImport[0].membership.groupID,secondImport[0].membership.groupID);XCTAssertEqual(firstImport[0].membership.productionID,secondImport[0].membership.productionID);XCTAssertEqual(mac.documents.count,5)
        XCTAssertEqual(try repo.productionSnapshot(firstImport[0].slot).map(\.snapshot),firstImport.map(\.snapshot))
        let originalRepo=try Repository(url:root.appendingPathComponent("reports.sqlite3"));XCTAssertEqual(try originalRepo.productionSnapshot(unrelated).count,1);XCTAssertEqual(try originalRepo.productionSnapshot(before[0].slot).map(\.snapshot),before.map(\.snapshot))
        let reexport=await mac.prepareProjectExport();let returned=try XCTUnwrap(reexport),roundtrip=try ProductionArchive.read(returned,to:root.appendingPathComponent("returned"));XCTAssertEqual(roundtrip.manifest.days.map(\.id),prepared.manifest.days.map(\.id));for i in 0..<2 {XCTAssertEqual(roundtrip.days[i].snapshot.current,prepared.days[i].snapshot.current);XCTAssertEqual(roundtrip.days[i].snapshot.previous,prepared.days[i].snapshot.previous);XCTAssertEqual(roundtrip.days[i].snapshot.state.resources,prepared.days[i].snapshot.state.resources)}
    }
    @MainActor func testExplicitLegacyLinkStaleMembershipAndTrashExclusion()async throws {
        let root=try root(),prefs=UserDefaults(suiteName:UUID().uuidString)!,store=Store(root:root,preferences:prefs);store.open(.fullHandoffFixture());let a=store.slot;store.open(.fullHandoffFixture());let b=store.slot;store.open(.fullHandoffFixture());let c=store.slot
        let requests=try store.linkableDays();XCTAssertEqual(requests.count,2);let link=try XCTUnwrap(requests.first{$0.id==a});store.linkDay(link)
        let repo=try Repository(url:root.appendingPathComponent("reports.sqlite3"));XCTAssertEqual(try repo.productionSnapshot(c).map(\.slot),[c,a]);XCTAssertEqual(try repo.productionSnapshot(b).count,1)
        XCTAssertThrowsError(try repo.linkDay(a,to:b,expected:link.expected,targetExpected:repo.membership(b)))
        store.deleteReport(try store.deletionRequest(for:a));XCTAssertEqual(try repo.productionSnapshot(c).count,1);store.restoreDeletedReport(a);XCTAssertEqual(try repo.productionSnapshot(c).map(\.slot),[c,a])
    }
    @MainActor func testProductionImportRollsBackAllDaysAndRejectsOverwrite()async throws {
        let root=try root(),(store,_,_,_)=try await fixture(root);let exported=await store.prepareProjectExport();let output=try XCTUnwrap(exported),p=try ProductionArchive.read(output,to:root.appendingPathComponent("verify")),repo=try Repository(url:root.appendingPathComponent("reports.sqlite3")),before=try repo.list().map(\.slot),slots=[UUID().uuidString,UUID().uuidString]
        XCTAssertThrowsError(try repo.importProduction(p,slots:slots,failBeforeCommit:true));XCTAssertEqual(try repo.list().map(\.slot),before);XCTAssertThrowsError(try repo.membership(slots[0]));XCTAssertThrowsError(try repo.importProduction(p,slots:[before[0],slots[1]]));XCTAssertEqual(try repo.list().map(\.slot),before)
        var bad=p;bad.manifest.activeDayID=UUID().uuidString;XCTAssertThrowsError(try repo.importProduction(bad,slots:slots))
        bad=p;bad.manifest.days[1].id=bad.manifest.days[0].id;XCTAssertThrowsError(try repo.importProduction(bad,slots:slots))
        bad=p;bad.manifest.days.removeLast();XCTAssertThrowsError(try repo.importProduction(bad,slots:slots))
        bad=p;bad.days[0].snapshot.current=Data();XCTAssertThrowsError(try repo.importProduction(bad,slots:slots));XCTAssertEqual(try repo.list().map(\.slot),before)
    }
    func testSchemaFourMigrationKeepsSnapshotsAndStartsIndependentGroups()throws {
        let root=try root(),path=root.appendingPathComponent("reports.sqlite3");var db:OpaquePointer?;XCTAssertEqual(sqlite3_open(path.path,&db),SQLITE_OK);defer{sqlite3_close(db)}
        let bytes=try Exchange.export(.fullHandoffFixture(),device:"Migration QA"),hex=bytes.map{String(format:"%02x",$0)}.joined(),a=UUID().uuidString,b=UUID().uuidString
        let sql="CREATE TABLE documents(slot TEXT PRIMARY KEY,title TEXT NOT NULL,revision INTEGER NOT NULL,current BLOB NOT NULL,previous BLOB,deleted INTEGER NOT NULL DEFAULT 0,deleted_at REAL,deletion_token TEXT,project_state BLOB);CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT NOT NULL);CREATE TABLE purged_slots(slot TEXT PRIMARY KEY);INSERT INTO documents(slot,title,revision,current,previous) VALUES('\(a)','Same Title',18,X'\(hex)',X'\(hex)'),('\(b)','Same Title',18,X'\(hex)',X'\(hex)');PRAGMA user_version=4;"
        XCTAssertEqual(sqlite3_exec(db,sql,nil,nil,nil),SQLITE_OK);let repo=try Repository(url:path);XCTAssertNotEqual(try repo.membership(a).groupID,try repo.membership(b).groupID);XCTAssertEqual(try repo.projectSnapshot(a).current,bytes);XCTAssertEqual(try repo.projectSnapshot(a).previous,bytes);XCTAssertEqual(try repo.productionSnapshot(a).count,1)
    }
    @MainActor func testExpiredDayCleanupKeepsOtherDaysAndSharedFiles()async throws {
        final class Clock {var date=Date(timeIntervalSince1970:2_000_000_000)}
        let clock=Clock(),root=try root(),(store,_,days,_)=try await fixture(root,now:{clock.date})
        store.select(days[1].slot);let before=store.report,shared=try XCTUnwrap(store.projectState.resources.first{$0.name=="Shared reference.pdf"}),file=try ProjectArchive.blobURL(root.appendingPathComponent("ProjectFiles/"+store.slot),shared.sha256),bytes=try Data(contentsOf:file)
        store.deleteReport(try store.deletionRequest(for:days[0].slot));clock.date.addTimeInterval(Repository.trashRetention-1);store.cleanupExpiredTrash();XCTAssertEqual(store.deletedDocuments.count,1)
        clock.date.addTimeInterval(1);store.cleanupExpiredTrash();XCTAssertTrue(store.deletedDocuments.isEmpty);XCTAssertEqual(store.report,before);XCTAssertEqual(try Data(contentsOf:file),bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent("ProjectFiles/"+days[0].slot).path));XCTAssertEqual(store.productionDayNames().count,1)
    }
    @MainActor func testFailedFileStagingNeverChangesExistingReports()async throws {
        let root=try root(),(phone,prefs,_,_)=try await fixture(root);let exported=await phone.prepareProjectExport();let archive=try XCTUnwrap(exported),mac=Store(root:root.appendingPathComponent("Mac"),preferences:prefs);mac.open(Report());let old=mac.slot,repo=try Repository(url:mac.root.appendingPathComponent("reports.sqlite3")),before=try repo.projectSnapshot(old)
        let p=try await mac.prepareProjectImport(archive),resource=try XCTUnwrap(p.days[0].snapshot.state.resources.first);try FileManager.default.removeItem(at:ProjectArchive.blobURL(p.folder,resource.sha256))
        do {try await mac.acceptProduction(p,applyPreferences:false);XCTFail("Damaged staging accepted")} catch {}
        XCTAssertEqual(mac.documents.count,1);XCTAssertEqual(try repo.projectSnapshot(old),before);XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:mac.root.appendingPathComponent("ProjectFiles").path).isEmpty);mac.discardProject(p)
    }
    func testProductionMetadataMemoryAndMissingManifestFailClosed()throws {
        let root=try root();var days:[ProductionArchive.Day]=[],blobs:[ProjectArchive.Blob]=[]
        for i in 1...3 {let hash=String(repeating:String(i),count:64),blob=ProjectArchive.Blob(sha256:hash,size:UInt64(Exchange.limit));blobs.append(blob);days.append(ProductionArchive.Day(id:UUID().uuidString,report:ProjectArchive.Manifest(device:"QA",current:hash,state:ProjectArchive.State(),blobs:[blob])))}
        let m=ProductionArchive.Manifest(productionID:UUID().uuidString,activeDayID:days[0].id,days:days,blobs:blobs);XCTAssertThrowsError(try ProductionArchive.validate(m))
        var repeated=m;for i in repeated.days.indices {repeated.days[i].report=m.days[0].report};repeated.blobs=[m.blobs[0]];XCTAssertThrowsError(try ProductionArchive.validate(repeated))
        let payload=root.appendingPathComponent("blob");try Data("test".utf8).write(to:payload);let fingerprint=try ProjectZIP.fingerprint(payload),archive=root.appendingPathComponent("no-manifest.camreport");try ProjectZIP.write([ProjectZIP.Input(name:"payloads/"+fingerprint.sha256,url:payload,fingerprint:fingerprint)],to:archive)
        let staging=root.appendingPathComponent("never-created");XCTAssertThrowsError(try ProductionArchive.read(archive,to:staging));XCTAssertFalse(FileManager.default.fileExists(atPath:staging.path))
    }
    @MainActor func testUnknownProductionFieldsRejectedWithoutStagingOrDataLoss()async throws {
        let root=try root(),(store,_,_,_)=try await fixture(root);let exported=await store.prepareProjectExport();let archive=try XCTUnwrap(exported),p=try ProductionArchive.read(archive,to:root.appendingPathComponent("verify"))
        var object=try JSONSerialization.jsonObject(with:Exchange.encoder().encode(p.manifest)) as! [String:Any];object["futureCriticalField"]="must not discard";let meta=root.appendingPathComponent("metadata");try JSONSerialization.data(withJSONObject:object).write(to:meta)
        var inputs=[ProjectZIP.Input(name:"manifest.json",url:meta,fingerprint:try ProjectZIP.fingerprint(meta))]
        for b in p.manifest.blobs {let file=try ProjectArchive.blobURL(p.folder,b.sha256);inputs.append(ProjectZIP.Input(name:"payloads/"+b.sha256,url:file,fingerprint:try ProjectZIP.fingerprint(file)))}
        let bad=root.appendingPathComponent("unknown-fields.camreport");try ProjectZIP.write(inputs,to:bad);let staging=root.appendingPathComponent("no-import");XCTAssertThrowsError(try ProductionArchive.read(bad,to:staging));XCTAssertFalse(FileManager.default.fileExists(atPath:staging.path));XCTAssertEqual(store.documents.count,3)
    }

}
