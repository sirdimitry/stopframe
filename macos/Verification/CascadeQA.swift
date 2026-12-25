import Foundation
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
@main struct SandboxQA {
    @MainActor static func main() async {
        setbuf(stdout,nil)
        do {
            let root=FileManager.default.temporaryDirectory.appendingPathComponent("stopframe-qa-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            defer{try? FileManager.default.removeItem(at:root)}
            guard let resources=Bundle.main.resourceURL else {fatalError("No app resources")}
            let files=try FileManager.default.contentsOfDirectory(at:resources.appendingPathComponent("QAClips"),includingPropertiesForKeys:nil).filter{$0.pathExtension=="mp4"}.sorted{$0.lastPathComponent<$1.lastPathComponent}
            var local:[URL]=[]
            for f in files {let target=root.appendingPathComponent(f.lastPathComponent);try FileManager.default.copyItem(at:f,to:target);local.append(target)}
            let state=AppState();state.videos=[];state.frameCandidates=[];await state.importFiles(local)
            guard state.videoSources.count==4 else {throw NSError(domain:"QA import",code:1,userInfo:[NSLocalizedDescriptionKey:state.message ?? "import failed"])}
            let first=state.videoSources[0];let key=LogoSlotKey.resolve(aspect:first.logoAspect,orientation:first.orientation,side:.left)
            let manual=FrameCandidate(videoID:first.id,frameIndex:0,timestampSeconds:0,origin:.manual,logoPlacement:LogoPlacement(slotKey:key))
            state.frameCandidates.append(manual)
            print("ONE_BUTTON_START",state.videoSources.count)
            let start=CFAbsoluteTimeGetCurrent();state.startAnalysis(count:4);var prior="",observed=false
            while state.isAnalyzing && CFAbsoluteTimeGetCurrent()-start<180 {
                let current=state.analysisStatus
                if current != prior {print(current);prior=current}
                if current.contains("уточнение резкости") || current.contains("анализ кадров") {observed=true}
                try await Task.sleep(for:.milliseconds(100))
            }
            guard !state.isAnalyzing else{state.stopAnalysis();throw NSError(domain:"QA timeout",code:2)}
            let warning=state.message ?? "";print("WARNING",warning)
            let automatic=state.frameCandidates.filter{$0.origin == .auto};let counts=state.videoSources.map{v in (v.fileName,automatic.filter{$0.videoID==v.id}.count)}
            let elapsed=CFAbsoluteTimeGetCurrent()-start
            print("PICKS",counts,"SECONDS",elapsed,"ADVANCED",observed,"MANUAL",state.frameCandidates.contains(where:{$0.id==manual.id}))
            let dest=AppPaths.applicationSupportDirectory().appendingPathComponent("qa-picks",isDirectory:true)
            if FileManager.default.fileExists(atPath:dest.path){try FileManager.default.removeItem(at:dest)}; try FileManager.default.createDirectory(at:dest,withIntermediateDirectories:true)
            print("QA_DEST",dest.path)
            var results:[[String:Any]]=[]
            for v in state.videoSources {
                var bookmark=v.bookmark;guard let url=try? bookmark.resolve() else{continue}
                let gen=AVAssetImageGenerator(asset:AVURLAsset(url:url));gen.appliesPreferredTrackTransform=true;gen.maximumSize=CGSize(width:960,height:960);gen.requestedTimeToleranceBefore = .zero;gen.requestedTimeToleranceAfter = .zero
                let picks=automatic.filter{$0.videoID==v.id};results.append(["clip":v.fileName,"duration":v.durationSeconds,"picks":picks.map(\.timestampSeconds)])
                for (i,pick) in picks.enumerated(){if let im=try? await VideoReader.readFrame(url:url,at:CMTime(seconds:pick.timestampSeconds,preferredTimescale:60000)) {guard SharpnessAnalyzer.score(of:im)>8 else{throw NSError(domain:"QA blank exported frame",code:5)};let path=dest.appendingPathComponent("\(v.fileName)-\(i).jpg");if let d=CGImageDestinationCreateWithURL(path as CFURL,UTType.jpeg.identifier as CFString,1,nil){CGImageDestinationAddImage(d,im,nil);CGImageDestinationFinalize(d)}}else{throw NSError(domain:"QA missing exported frame",code:6)}}
            }
            try JSONSerialization.data(withJSONObject:["seconds":elapsed,"results":results],options:.prettyPrinted).write(to:dest.appendingPathComponent("results.json"))
            guard observed,!warning.contains("недоступен"),!warning.contains("прерван"),!warning.contains("не найдены"),counts.allSatisfy({$0.1>0}),state.frameCandidates.contains(where:{$0.id==manual.id}) else {throw NSError(domain:"QA advanced selection",code:3)}
            let previous=state.frameCandidates.count
            state.startAnalysis(count:4);try await Task.sleep(for:.milliseconds(300));state.stopAnalysis();try await Task.sleep(for:.seconds(1));guard !state.isAnalyzing,state.frameCandidates.count==previous else{throw NSError(domain:"QA cancel",code:4)}
            print("SANDBOX_ONE_BUTTON_PASS")
        }catch{print("SANDBOX_ONE_BUTTON_FAIL",error);exit(1)}
    }
}
