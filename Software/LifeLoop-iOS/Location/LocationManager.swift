//
//  LocationManager.swift
//  LifeLoop
//
//  Created by Jes206 on 9/2/26.
//

// Load Apple's library of GPS and location tools
import CoreLocation
import Observation

// NSObject is base class for Apple and is used to talk to older frameworks such as CoreLocation
// Tells swift that class has the functions required to obtain GPS coordinates

@Observable
final class LocationManager: NSObject, CLLocationManagerDelegate {
    // CLLocationManager is the system object that communicates with the actual antenna; made private so that no other file can interact with it and made into constant so it cannot be overwritten
    @ObservationIgnored private let manager = CLLocationManager()

    private(set) var latitude = 0.0
    private(set) var longitude = 0.0
    private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined

    var isPermissionDenied: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    // Init is our constructor (runs soon as class is created)
    // Requires override since NSObject contains a default empty init(), we are replacing the parent default version
    // super.init is called to allow parent class to setup first

    override init() {
        super.init()

        // Manager finds location and gives it to LocationManager class
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = 20
        let status = manager.authorizationStatus
        authorizationStatus = status
        handleAuthorization(status)
    }

    private func handleAuthorization(_ status: CLAuthorizationStatus) {
        authorizationStatus = status
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            if let cached = manager.location {
                updateCoordinates(from: cached)
            }
            manager.startUpdatingLocation()
            manager.requestLocation()
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            manager.stopUpdatingLocation()
        @unknown default:
            manager.stopUpdatingLocation()
        }
    }

    private func updateCoordinates(from location: CLLocation) {
        let lat = location.coordinate.latitude
        let lon = location.coordinate.longitude
        guard CLLocationCoordinate2DIsValid(location.coordinate), (lat != 0 || lon != 0) else { return }

        if Thread.isMainThread {
            latitude = lat
            longitude = lon
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.latitude = lat
                self?.longitude = lon
            }
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        if Thread.isMainThread {
            handleAuthorization(status)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.handleAuthorization(status)
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // GPS could send an empty list so guard let checks the list to see if locations.last has data and if it does store it in latestLocation. If empty abort function to avoid app crashes.
        guard let latestLocation = locations.last else { return }
        updateCoordinates(from: latestLocation)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        print("Location update error: \(error.localizedDescription)")
    }
}
