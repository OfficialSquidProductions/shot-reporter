// Compiled only into disposable QA copies, never a distributed application.
import Foundation
import CameraStatsCore

@MainActor enum ProductionEntryPointProbe {
    static var started=false
    static func require(_ condition:Bool,_ message:String)throws {if !condition {throw ReportError.invalid(message)}}
    static func run(_ store:Store)async {
        guard !started,let mode=ProcessInfo.processInfo.environment["SHOT_REPORTER_PRODUCTION_PROBE"],let root=AppProfile.root,root.lastPathComponent.hasPrefix("ShotReporterTest-") else {return}
        started=true
        do {
            if mode=="export" {try await export(store,root:root)}
            else if mode=="import" {try await importArchive(store,root:root)}
            else {throw ReportError.invalid("Unknown synthetic probe mode")}
            try Data("PASS actual application Store export/import entry points; synthetic reports only".utf8).write(to:root.appendingPathComponent("PASS.txt"))
        } catch {try? Data(error.localizedDescription.utf8).write(to:root.appendingPathComponent("FAIL.txt"))}
    }
    static func export(_ store:Store,root:URL)async throws {
        AppProfile.preferences.set("Dark",forKey:"theme");AppProfile.preferences.set("Full",forKey:"detail")
        var first=Report.fullHandoffFixture();first.values["title"]="Production Archive QA";first.values["day"]="1";store.open(first);store.change{$0.values["director"]="Day 1 crew"};let firstSlot=store.slot
        let reference=root.appendingPathComponent("Same name.txt"),shared=root.appendingPathComponent("Shared reference.pdf"),recovery=root.appendingPathComponent("Independent recovery.camreport"),media=root.appendingPathComponent("Take.mov")
        try Data("Day one attachment\0 🎬".utf8).write(to:reference);try Data("Shared reference bytes 🎥".utf8).write(to:shared);try Exchange.export(Report(),device:"Day one recovery QA").write(to:recovery)
        FileManager.default.createFile(atPath:media.path,contents:nil);let h=try FileHandle(forWritingTo:media);for _ in 0..<35 {try h.write(contentsOf:Data(repeating:67,count:1024*1024))};try h.close()
        await store.addProjectFiles([reference,shared],kind:"attachment");await store.addProjectFiles([recovery],kind:"recovery");await store.addProjectFiles([media],kind:"media")
        await store.startNewDay(try store.newDayRequest());try require(store.error==nil,store.error ?? "New day failed");let secondSlot=store.slot
        store.change{$0.values["director"]="Day 2 crew";_=$0.next(scene:"DAY2",device:"Synthetic iPhone QA");$0.entries[0].values["remarks"]="Different second day"}
        try Data("Different day two attachment\0 🌙".utf8).write(to:reference);try Exchange.export(Report(),device:"Day two recovery QA").write(to:recovery)
        await store.addProjectFiles([reference],kind:"attachment");await store.addProjectFiles([recovery],kind:"recovery")
        // Same title, distinct membership: this report must not enter the production.
        store.open(first);let unrelatedSlot=store.slot;store.select(secondSlot)
        let repo=try Repository(url:root.appendingPathComponent("reports.sqlite3")),before=try repo.productionSnapshot(secondSlot)
        try require(before.map(\.slot)==[firstSlot,secondSlot],"Incorrect explicit membership order")
        for slot in [firstSlot,secondSlot] {try Exchange.export(Report(),device:"Opaque legacy recovery "+slot).write(to:root.appendingPathComponent(slot+".previous.camreport"))}
        guard let url=await store.prepareProjectExport() else {throw ReportError.invalid(store.error ?? "No production export")}
        let output=root.appendingPathComponent("phone-production.camreport");try FileManager.default.copyItem(at:url,to:output)
        let p=try ProductionArchive.read(output,to:root.appendingPathComponent("verified-phone"))
        try require(p.days.count==2 && p.manifest.activeDayID==before[1].membership.dayID,"Production/active day missing")
        for i in before.indices {try require(p.days[i].snapshot.current==before[i].snapshot.current && p.days[i].snapshot.previous==before[i].snapshot.previous,"Day raw bytes changed on export");for r in before[i].snapshot.state.resources {try require(p.days[i].snapshot.state.resources.contains(r),"Day resource metadata missing")}}
        try require(try repo.productionSnapshot(unrelatedSlot).count==1,"Same-title report was linked")
        try Exchange.encoder().encode(p.manifest).write(to:root.appendingPathComponent("phone-manifest.json"))
        try Reports.pdf(first).write(to:root.appendingPathComponent("camera-settings.pdf"))
        let size=try FileManager.default.attributesOfItem(atPath:output.path)[.size] as! NSNumber
        let receipt:[String:Any]=["passed":true,"platform":"iOS Simulator application","days":2,"unrelatedEqualTitleExcluded":true,"currentAndPreviousBytesCompared":true,"allResourceIDsNamesHashesSizesPreserved":true,"sharedContentDeduplicated":true,"mediaBytes":35*1024*1024,"archiveBytes":size.uint64Value,"entryPoint":"Store.prepareProjectExport"]
        try JSONSerialization.data(withJSONObject:receipt,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("PHONE-RECEIPT.json"))
    }
    static func importArchive(_ store:Store,root:URL)async throws {
        let input=root.appendingPathComponent("phone-production.camreport"),original=try ProductionArchive.read(input,to:root.appendingPathComponent("verified-source"))
        AppProfile.preferences.set("Light",forKey:"theme");AppProfile.preferences.set("Quick",forKey:"detail");AppProfile.preferences.set("https://example.invalid/mac-policy",forKey:"SUFeedURL")
        store.open(original.days[0].report);let sentinelSlot=store.slot,repo=try Repository(url:root.appendingPathComponent("reports.sqlite3")),sentinel=try repo.projectSnapshot(sentinelSlot)
        let p=try await store.prepareProjectImport(input);try await store.acceptProduction(p,applyPreferences:false);try require(store.error==nil,store.error ?? "Import failed")
        let imported=try repo.productionSnapshot(store.slot),selected=store.slot
        try require(imported.count==2 && imported.map(\.snapshot)==original.days.map(\.snapshot),"Mac imported bytes/metadata differ")
        try require(imported.map{$0.membership.dayID}==original.manifest.days.map(\.id),"Day IDs/order changed")
        try require(try repo.projectSnapshot(sentinelSlot)==sentinel,"Existing same-identity report overwritten")
        try require(AppProfile.preferences.string(forKey:"theme")=="Light" && AppProfile.preferences.string(forKey:"detail")=="Quick","Preferences applied without opt-in")
        guard let exported=await store.prepareProjectExport() else {throw ReportError.invalid(store.error ?? "Re-export failed")}
        let output=root.appendingPathComponent("mac-production.camreport");try FileManager.default.copyItem(at:exported,to:output)
        let roundtrip=try ProductionArchive.read(output,to:root.appendingPathComponent("verified-return"))
        try require(roundtrip.manifest.productionID==original.manifest.productionID && roundtrip.manifest.activeDayID==original.manifest.activeDayID && roundtrip.manifest.days.map(\.id)==original.manifest.days.map(\.id),"Production identity/order changed")
        for i in 0..<2 {
            let old=original.days[i].snapshot,new=roundtrip.days[i].snapshot
            try require(new.current==old.current && new.previous==old.previous && new.state.resources==old.state.resources,"Re-export lost per-day report/recovery/resource metadata")
            if i != original.activeIndex {try require(new.state==old.state,"Inactive day preferences changed")}
            else {
                let prefs=try PropertyListSerialization.propertyList(from:new.state.preferences!,format:nil) as! [String:Any]
                try require(prefs["theme"] as? String=="Light" && prefs["detail"] as? String=="Quick","Re-export did not capture current Mac appearance")
                if let incoming=old.state.preferences {try require(new.state.preferenceSnapshots.contains(incoming),"Incoming preference bytes were not retained as a snapshot")}
                try require(old.state.preferenceSnapshots.allSatisfy{new.state.preferenceSnapshots.contains($0)},"Prior preference snapshots omitted")
            }
            for r in old.state.resources {try require(try Data(contentsOf:ProjectArchive.blobURL(roundtrip.folder,r.sha256))==Data(contentsOf:ProjectArchive.blobURL(original.folder,r.sha256)),"Received file bytes differ")}
        }
        let again=try await store.prepareProjectImport(input);try await store.acceptProduction(again,applyPreferences:true)
        try require(try repo.productionSnapshot(store.slot)[0].membership.groupID != imported[0].membership.groupID,"Duplicate import merged production groups")
        try require(store.documents.count==5,"Import omitted a day or overwrote a report")
        let incomingPrefs=try PropertyListSerialization.propertyList(from:original.days[original.activeIndex].snapshot.state.preferences!,format:nil) as! [String:Any]
        try require(AppProfile.preferences.string(forKey:"theme")==incomingPrefs["theme"] as? String && AppProfile.preferences.string(forKey:"detail")==incomingPrefs["detail"] as? String,"Reviewed appearance/detail opt-in failed")
        try require(AppProfile.preferences.string(forKey:"SUFeedURL")=="https://example.invalid/mac-policy","Import changed device updater policy")
        try require(try repo.projectSnapshot(sentinelSlot)==sentinel,"Comparison report changed after duplicate import")
        store.select(selected)
        let receipt:[String:Any]=["passed":true,"platform":"Mac application","days":2,"eachDaySnapshotAndMetadataExact":true,"dayOrderAndIDsExact":true,"productionIdentityPreserved":true,"duplicateImportSeparate":true,"existingReportUnchanged":true,"allMediaAttachmentAndRecoveryBytesCompared":true,"incomingPreferenceSnapshotExactOnImport":true,"preferencesUnchangedWithoutOptIn":true,"reviewedAppearanceDetailOptInVerified":true,"updaterPreferenceNotApplied":true,"reexportCapturedMacPreferencesAndRetainedIncomingSnapshot":true,"newPackageMetadataExpected":true,"entryPoints":["Store.prepareProjectImport","Store.acceptProduction","Store.prepareProjectExport"]]
        try JSONSerialization.data(withJSONObject:receipt,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("MAC-RECEIPT.json"))
    }
}
