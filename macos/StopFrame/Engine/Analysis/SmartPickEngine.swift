import AVFoundation
import Vision
import CoreGraphics

/// Standalone native orchestration: decode exact frames, score in compact
/// batches, then run slower validation only on a handful of good alternatives.
enum SmartPickEngine {
    private struct Sample {
        let id:String
        let timestamp:Double
        let sharpness:Double
        let fingerprint:FrameFingerprint
        let visual:VNFeaturePrintObservation?
        let embedding:[Float]
        let subject:Double
        let faceState:String
        var hasFace:Bool {faceState != "none"}
    }
    private struct Pending {
        let id:String
        let timestamp:Double
        let sharpness:Double
        let fingerprint:FrameFingerprint
        let visual:VNFeaturePrintObservation?
        let input:AIFrameInput
    }
    private struct Group {
        var samples:[Sample]
        var bestSharp:Double
        var faceSharp:Double
        var sceneSharp:Double
        init(samples:[Sample]) {self.samples=samples;bestSharp=samples.map(\.sharpness).max() ?? 0;faceSharp=samples.filter(\.hasFace).map(\.subject).max() ?? 0;sceneSharp=samples.filter{!$0.hasFace}.map(\.subject).max() ?? 0}
        mutating func append(_ sample:Sample) {samples.append(sample);bestSharp=max(bestSharp,sample.sharpness);if sample.hasFace{faceSharp=max(faceSharp,sample.subject)}else{sceneSharp=max(sceneSharp,sample.subject)}}
        var middle:Double {samples[samples.count/2].timestamp}
    }
    private static func analysisImage(_ image:CGImage)->CGImage? {
        let edge=max(image.width,image.height);guard edge>0 else{return nil}
        if edge<=960{return image}
        let scale=960.0/Double(edge),w=max(1,Int((Double(image.width)*scale).rounded())),h=max(1,Int((Double(image.height)*scale).rounded()))
        guard let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else{return nil}
        ctx.interpolationQuality = .high;ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h));return ctx.makeImage()
    }
    static func embeddingDistance(_ x:[Float],_ y:[Float])->Double {
        guard x.count==y.count,!x.isEmpty else{return 1}
        return max(0, min(2, 1-Double(zip(x,y).reduce(Float(0)){$0+$1.0*$1.1})))
    }
    private static func distance(_ a:Sample,_ b:Sample)->Double {embeddingDistance(a.embedding,b.embedding)}
    private static func duplicate(_ a:Sample,_ b:Sample)->Bool {
        let d=distance(a,b)
        if d<0.138 {return true}
        if let av=a.visual,let bv=b.visual, let v=FeaturePrintAnalyzer.distance(av,bv),v<0.38 {return true}
        let gap=abs(a.timestamp-b.timestamp)
        if gap<1.6 {
            if d<0.35 {return true}
            if let av=a.visual,let bv=b.visual,let v=FeaturePrintAnalyzer.distance(av,bv),v<0.75{return true}
        } else if gap<3.0 {
            if d<0.25 {return true}
            if let av=a.visual,let bv=b.visual,let v=FeaturePrintAnalyzer.distance(av,bv),v<0.60{return true}
        }
        return a.fingerprint.isSimilar(to:b.fingerprint)
    }
    /// Reject linear dissolves even if Laplacian sees two superimposed sharp
    /// edges. A blend must fit the neighbors substantially better than either.
    static func isBlend(_ previous:FrameFingerprint,_ current:FrameFingerprint,_ next:FrameFingerprint)->Bool {
        let p=previous.gray,x=current.gray,q=next.gray
        guard p.count==x.count,x.count==q.count,!x.isEmpty else{return false}
        var denominator=0.0,numerator=0.0,aError=0.0,bError=0.0
        for i in x.indices {let d=(p[i]-q[i])/255,y=(x[i]-q[i])/255,z=(x[i]-p[i])/255;denominator+=d*d;numerator+=d*y;aError+=z*z;bError+=y*y}
        guard denominator>1e-8 else{return false};let alpha=numerator/denominator
        guard alpha>0.25,alpha<0.75 else{return false}
        let error=sqrt(min(aError,bError)/Double(x.count));guard error>0.085 else{return false}
        var res=0.0;for i in x.indices {let r=(x[i]-(alpha*p[i]+(1-alpha)*q[i]))/255;res+=r*r}
        return sqrt(res/Double(x.count))/error<0.78
    }

    static func pick(video:VideoItem,targetCount:Int,settings:Settings,worker:AIWorker,
                     emit:(AutoPickEvent)->Void) async throws -> [FrameCandidate] {
        guard !video.isPhoto,video.durationSeconds>0 else{return []}
        var bookmark=video.bookmark
        guard let url=try? bookmark.resolve() else{emit(.warning("Нет доступа к \(video.fileName). Добавьте файл заново."));return []}
        let granted=url.startAccessingSecurityScopedResource();defer{if granted{url.stopAccessingSecurityScopedResource()}}
        let generator=AVAssetImageGenerator(asset:AVURLAsset(url:url));generator.appliesPreferredTrackTransform=true;generator.maximumSize=CGSize(width:960,height:960)
        generator.requestedTimeToleranceBefore = .zero;generator.requestedTimeToleranceAfter = .zero
        let fps=video.fps.isFinite && video.fps>0 ? video.fps:25
        let maxFrame=max(0,Int((video.durationSeconds*fps).rounded(.down))-1)
        func canonical(_ t:Double)->Double {Double(max(0,min(maxFrame,Int((t*fps).rounded()))))/fps}
        func read(_ t:Double) async -> CGImage? {
            guard !Task.isCancelled else{return nil}
            do{return try await generator.image(at:CMTime(seconds:t,preferredTimescale:60000)).image}
            catch{return try? await FFmpegBridge.shared.frame(url,seconds:t,maxDimension:960)}
        }
        var pending:[Pending]=[];var serial=0
        func flush() async throws -> [Sample] {
            guard !pending.isEmpty else{return []}
            let batch=pending;pending.removeAll(keepingCapacity:true)
            let records=try await worker.scan(batch.map(\.input))
            return zip(batch,records).map {p,r in Sample(id:p.id,timestamp:p.timestamp,sharpness:p.sharpness,fingerprint:p.fingerprint,visual:p.visual,embedding:r.embedding ?? [],subject:r.subject_sharpness ?? 0,faceState:r.face_state ?? "bad")}
        }
        func stage(_ t:Double) async throws {
            try Task.checkCancellation();let t=canonical(t)
            guard let image=await read(t) else{return}
            serial+=1;let id="f\(serial)"
            let input=try worker.stage(image,id:id)
            pending.append(Pending(id:id,timestamp:t,sharpness:SharpnessAnalyzer.score(of:image),fingerprint:FrameFingerprint(image),visual:FeaturePrintAnalyzer.featurePrint(for:image),input:input))
        }
        defer{worker.discard(pending.map(\.input))}
        // 2 Hz on clips; bound the coarse pass of multi-hour broadcasts. The
        // precise neighborhood is always sampled independently of this stride.
        let stride=max(0.5,min(2.0,video.durationSeconds/1800))
        var samples:[Sample]=[];var t=0.0;var last = -1.0
        while t<video.durationSeconds {
            try Task.checkCancellation();let now=canonical(t)
            if now != last {try await stage(now);last=now}
            if pending.count>=8 {samples += try await flush();emit(.status("\(video.fileName) · анализ кадров \(Int(t)) / \(Int(ceil(video.durationSeconds))) с"))}
            t+=stride
        }
        samples += try await flush();guard !samples.isEmpty else{return []}
        let globalMax=samples.map(\.sharpness).max() ?? 0;let globalFloor=max(8,globalMax*0.28)
        var transitions=Set<String>()
        if samples.count>2 {for i in 1..<(samples.count-1) {
            let a=samples[i-1],b=samples[i],c=samples[i+1]
            if distance(a,c)>0.25 && distance(a,b)>0.12 && distance(b,c)>0.12 && isBlend(a.fingerprint,b.fingerprint,c.fingerprint){transitions.insert(b.id)}
        }}
        let clean=samples.filter{!transitions.contains($0.id)}
        guard !clean.isEmpty else{return []}
        var groups:[Group]=[]
        for s in clean {
            // Sequential clustering avoids comparing every pair of a long file;
            // the final selection performs global duplicate/coverage checks.
            if let g=groups.last,let first=g.samples.first,let previous=g.samples.last,
               distance(s,first)<0.20 && distance(s,previous)<0.17 && s.timestamp-previous.timestamp<stride*2.1 {
                groups[groups.count-1].append(s)
            }else{groups.append(Group(samples:[s]))}
        }
        let count=min(targetCount,clean.count)
        var selected:[Sample]=[];var processed=Set<Int>()
        let attemptLimit=min(groups.count,max(12,count*4))
        func acceptable(_ s:Sample,group:Group)->Bool {
            guard s.sharpness>=max(globalFloor,group.bestSharp*0.30) else{return false}
            // Avoid reintroducing a pan-smear frame found between coarse samples.
            // A genuinely sharp recovery is still allowed, but a weak frame in
            // a time neighborhood with low focus and high scene movement is not.
            if s.sharpness<globalMax*0.40 {
                let nearby=samples.filter{abs($0.timestamp-s.timestamp)<=0.72}
                if nearby.filter({$0.sharpness<globalMax*0.28}).count>=2 {return false}
            }
            let subjectMax=(s.hasFace ? group.faceSharp:group.sceneSharp)
            let subjectFloor=max(3,subjectMax*(s.hasFace ? 0.35:0.25))
            return s.subject>=subjectFloor
        }
        func quality(_ s:Sample,group:Group)->Double {
            let sh=min(1,s.sharpness/max(1,group.bestSharp));let sub=(s.hasFace ? group.faceSharp:group.sceneSharp)
            return 0.52*sh+0.48*min(1,s.subject/max(1,sub)) - (s.faceState=="bad" ? 0.20:0)
        }
        // Refine up to two promising moments within this semantic group. The
        // second pass catches blinks, mouth gaps and subject motion between
        // coarse samples. Every accepted frame has been verified at its exact index.
        func refine(_ group:Group) async throws -> Sample? {
            let anchors=group.samples.sorted{quality($0,group:group)>quality($1,group:group)}.prefix(2)
            // Keep the other coarse samples as alternatives too: a speaking
            // subject may not close their mouth during the two best neighborhoods.
            var candidates=Array(group.samples.sorted{quality($0,group:group)>quality($1,group:group)}.prefix(16))
            for anchor in anchors {
                try Task.checkCancellation()
                var times=Set<Double>([anchor.timestamp])
                for offset in [-0.32,-0.20,-0.10,0.10,0.20,0.32] {let p=anchor.timestamp+offset;if p>=0,p<video.durationSeconds{times.insert(canonical(p))}}
                // The exact coarse record already exists; only decode neighbors.
                for p in times.sorted() where abs(p-anchor.timestamp)>0.00001 {try await stage(p)}
                let more=try await flush()
                candidates.append(anchor);candidates+=more.filter{distance($0,anchor)<0.19}
            }
            var seen=Set<Double>();candidates=candidates.filter{seen.insert($0.timestamp).inserted}
            let ordered=candidates.sorted{quality($0,group:group)>quality($1,group:group)}
            let chronological=candidates.sorted{$0.timestamp<$1.timestamp}
            var blendIDs=Set<String>()
            if chronological.count>2 {for i in 1..<(chronological.count-1) {
                let a=chronological[i-1],b=chronological[i],c=chronological[i+1]
                if c.timestamp-a.timestamp<0.8,distance(a,c)>0.25,distance(a,b)>0.12,distance(b,c)>0.12,isBlend(a.fingerprint,b.fingerprint,c.fingerprint){blendIDs.insert(b.id)}
            }}
            var verified=0
            var triedTimes:[Double]=[]
            for s in ordered {
                try Task.checkCancellation()
                if verified>=6 {break}
                guard !blendIDs.contains(s.id),s.faceState != "bad",acceptable(s,group:group),!selected.contains(where:{duplicate($0,s)}) else{continue}
                // Do not spend the entire Qwen budget on adjacent frames around
                // one prolonged mouth-open pose; inspect other seconds of a shot.
                if triedTimes.filter({abs($0-s.timestamp)<0.35}).count>=2 {continue}
                // Verify the exact same decoder that will be used to export a
                // still. AVAssetImageGenerator and AVAssetReader may differ at
                // the start/edit list of a video; never accept an exported black
                // frame just because the low-resolution search saw another one.
                guard let full=try? await VideoReader.readFrame(url:url,at:CMTime(seconds:s.timestamp,preferredTimescale:60000)),let image=analysisImage(full) else{continue}
                let finalSharp=SharpnessAnalyzer.score(of:image)
                guard finalSharp>=globalFloor else{continue}
                let finalFingerprint=FrameFingerprint(image)
                let scanInput=try worker.stage(image,id:s.id)
                guard let actual=try await worker.scan([scanInput]).first,let embedding=actual.embedding,let subject=actual.subject_sharpness,let faceState=actual.face_state else{continue}
                // If decoder timing produced an unrelated image, locate another
                // nearby frame rather than publishing an unverified timestamp.
                guard embeddingDistance(embedding,s.embedding)<0.20,faceState != "bad" else{continue}
                let final=Sample(id:s.id,timestamp:s.timestamp,sharpness:finalSharp,fingerprint:finalFingerprint,visual:FeaturePrintAnalyzer.featurePrint(for:image),embedding:embedding,subject:subject,faceState:faceState)
                guard acceptable(final,group:group),!selected.contains(where:{duplicate($0,final)}) else{continue}
                let input=try worker.stage(image,id:s.id);verified+=1;triedTimes.append(s.timestamp)
                let check=try await worker.verify([input]).first
                if check?.status=="good" {return final}
            }
            return nil
        }
        let representatives=groups.map{g in g.samples.max{quality($0,group:g)<quality($1,group:g)}!}
        while selected.count<count && processed.count<attemptLimit {
            try Task.checkCancellation()
            let eligible=groups.indices.filter{!processed.contains($0)}
            guard let next=eligible.max(by:{i,j in
                func score(_ k:Int)->Double {
                    let g=groups[k];let best=representatives[k]
                    let texture=min(1,g.bestSharp/max(1,globalMax));let focus=quality(best,group:g)
                    guard !selected.isEmpty else{return 0.65*texture+0.35*focus}
                    let semantic=selected.map{distance($0,best)}.min() ?? 0
                    let temporal=selected.map{abs($0.timestamp-g.middle)/max(1,video.durationSeconds)}.min() ?? 0
                    return 0.33*texture+0.25*focus+0.30*min(1,semantic)+0.12*min(1,temporal*2)
                }
                return score(i)<score(j)
            }) else{break}
            processed.insert(next);let group=groups[next]
            if group.samples.allSatisfy({s in selected.contains(where:{duplicate($0,s)})}){continue}
            emit(.status("\(video.fileName) · уточнение резкости, глаз и рта · \(selected.count) / \(count)"))
            if let s=try await refine(group) {selected.append(s)}
        }
        try Task.checkCancellation()
        if selected.count<targetCount {emit(.status("\(video.fileName) · найдено \(selected.count) различимых качественных кадров из \(targetCount). Повторы и сомнительные исключены."))}
        let key=LogoSlotKey.resolve(aspect:video.logoAspect,orientation:video.orientation,side:.left),slot=settings.logoSlots[key.stringValue] ?? LogoSlot()
        return selected.sorted{$0.timestamp<$1.timestamp}.map{FrameCandidate(videoID:video.id,frameIndex:Int(($0.timestamp*fps).rounded()),timestampSeconds:$0.timestamp,origin:.auto,logoPlacement:LogoPlacement(slotKey:key,offsetX:slot.offsetX,offsetY:slot.offsetY,scale:slot.scale),sharpnessScore:$0.sharpness)}
    }
}
