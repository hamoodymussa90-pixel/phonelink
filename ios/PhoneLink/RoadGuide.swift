import MapKit

@MainActor
final class RoadGuide {
    private var goal: CLLocationCoordinate2D?
    private var pending: MKDirections?
    private var nextRequest = Date.distantPast
    private var points: [MKMapPoint] = []
    private var lengths: [Double] = []
    private var turns: [(Double,String)] = []
    private var cursor = 0
    private var misses = 0
    private var lastSample = Date.distantPast
    private(set) var status = "Select a destination"

    func reset() {
        pending?.cancel()
        pending = nil
        points.removeAll()
        lengths.removeAll()
        turns.removeAll()
        cursor = 0
        misses = 0
        goal = nil
        nextRequest = .distantPast
        status = "Waiting for location"
    }

    private func load(_ route: MKRoute) {
        cursor = 0
        points = []
        lengths = []
        turns = []
        for step in route.steps {
            let line = step.polyline
            guard line.pointCount > 0 else { continue }
            for i in 0..<line.pointCount {
                let point = line.points()[i]
                let distance = points.last?.distance(to: point) ?? 0
                if distance >= 0.3 || points.isEmpty {
                    lengths.append((lengths.last ?? 0) + distance)
                    points.append(point)
                }
                if i == 0 && !step.instructions.isEmpty {
                    turns.append((lengths.last ?? 0,step.instructions))
                }
            }
        }
        status = points.count > 1 ? "Route ready" : "No driving route available"
    }

    private func request(_ origin: CLLocation, _ end: CLLocationCoordinate2D) {
        guard pending == nil, Date() >= nextRequest else { return }
        nextRequest = Date().addingTimeInterval(25)
        let r = MKDirections.Request()
        r.source = MKMapItem(placemark: MKPlacemark(coordinate: origin.coordinate))
        r.destination = MKMapItem(placemark: MKPlacemark(coordinate: end))
        r.transportType = .automobile
        let job = MKDirections(request:r)
        pending = job
        status = "Getting driving directions"
        Task { @MainActor in
            defer { if self.pending === job { self.pending = nil } }
            do {
                let result = try await job.calculate()
                guard self.pending === job else { return }
                if let route = result.routes.first { self.load(route) }
                else { self.status = "No driving route found" }
            } catch {
                if self.pending === job { self.status = "Directions unavailable. Retrying automatically." }
            }
        }
    }

    func update(_ fix: CLLocation, _ destination: [String:Any]) -> [String:Any] {
        guard let lat = destination["lat"] as? Double, let lon = destination["lon"] as? Double else {
            if goal != nil { reset() }
            status = "Select a destination"
            return [:]
        }
        let end = CLLocationCoordinate2D(latitude:lat, longitude:lon)
        if goal?.latitude != lat || goal?.longitude != lon { reset(); goal = end }
        guard fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 500,
              abs(fix.timestamp.timeIntervalSinceNow) < 15 else {
            status = "Waiting for precise GPS"
            return [:]
        }
        guard points.count >= 2 else { request(fix,end); return [:] }
        let here = MKMapPoint(fix.coordinate)
        var best = Double.infinity
        var index = cursor
        var match = points[cursor]
        for i in max(0,cursor-3)..<min(points.count-1,cursor+160) {
            let a = points[i], b = points[i+1]
            let dx = b.x-a.x, dy = b.y-a.y
            let t = max(0,min(1,((here.x-a.x)*dx+(here.y-a.y)*dy)/(dx*dx+dy*dy)))
            let foot = MKMapPoint(x:a.x+t*dx,y:a.y+t*dy)
            let gap = here.distance(to:foot)
            if gap < best { best = gap; index = i; match = foot }
        }
        if fix.horizontalAccuracy > 80 || best > max(45,fix.horizontalAccuracy*1.5) {
            if fix.horizontalAccuracy > 80 || best < 250 {
                if fix.horizontalAccuracy <= 80 && fix.timestamp != lastSample {
                    misses += 1
                    lastSample = fix.timestamp
                    if misses >= 3 { request(fix,end) }
                }
                status = fix.horizontalAccuracy > 80 ? "Preview only / GPS ?\(Int(fix.horizontalAccuracy)) m" : "Preview only / Checking route"
                return ["road":geometry(index,match),"turn":status]
            }
            if fix.timestamp != lastSample { misses += 1; lastSample = fix.timestamp }
            status = "Checking route"
            if misses >= 3 { request(fix,end) }
            return [:]
        }
        cursor = index
        misses = 0
        let along = lengths[index]+points[index].distance(to:match)
        let road = geometry(index,match)
        let next = turns.first { $0.0 > along+3 }
        let left = max(0,(next?.0 ?? lengths.last!) - along)
        let distance = left >= 1000 ? String(format:"%.1f km",left/1000) : "\(Int(left.rounded())) m"
        let text = next?.1 ?? "Destination"
        status = lengths.last! - along < 20 ? "Near destination" : distance + "  /  " + String(text.prefix(82))
        return ["road":road,"turn":status]
    }

    private func geometry(_ index: Int, _ match: MKMapPoint) -> [Int] {
        var road: [Int] = []
        for p in [match] + Array(points.dropFirst(index+1).prefix(47)) {
            let c = p.coordinate
            road.append(Int((c.latitude*100000).rounded()))
            road.append(Int((c.longitude*100000).rounded()))
        }
        return road
    }
}
