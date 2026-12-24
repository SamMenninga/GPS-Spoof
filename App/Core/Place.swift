import CoreLocation

struct Place: Codable, Hashable, Identifiable {
    var name: String
    var detail: String
    var latitude: Double
    var longitude: Double

    var id: String { "\(latitude),\(longitude)" }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var coordinateText: String {
        String(format: "%.5f, %.5f", locale: Locale(identifier: "en_US_POSIX"), latitude, longitude)
    }

    init(_ name: String, _ detail: String, _ latitude: Double, _ longitude: Double) {
        self.name = name
        self.detail = detail
        self.latitude = latitude
        self.longitude = longitude
    }

    init(coordinate: CLLocationCoordinate2D) {
        self.init("Dropped pin", "", coordinate.latitude, coordinate.longitude)
    }

    /// Reads "59.3293, 18.0686" typed into the search field.
    init?(coordinateText text: String) {
        let parts = text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace })
        guard parts.count == 2, let latitude = Double(parts[0]), let longitude = Double(parts[1]),
              (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        self.init("Coordinates", "", latitude, longitude)
    }

    static let stockholm = Place("Stockholm", "Sweden", 59.32932, 18.06858)

    static let sweden: [Place] = [
        stockholm,
        Place("Gothenburg", "Sweden", 57.70887, 11.97456),
        Place("Malmö", "Sweden", 55.60498, 13.00382),
        Place("Uppsala", "Sweden", 59.85856, 17.63893),
        Place("Linköping", "Sweden", 58.41086, 15.62157),
        Place("Visby", "Sweden", 57.63480, 18.29484),
        Place("Umeå", "Sweden", 63.82585, 20.26303),
        Place("Kiruna", "Sweden", 67.85580, 20.22528),
    ]

    static let world: [Place] = [
        Place("Oslo", "Norway", 59.91387, 10.75225),
        Place("Copenhagen", "Denmark", 55.67610, 12.56834),
        Place("Helsinki", "Finland", 60.16986, 24.93838),
        Place("London", "United Kingdom", 51.50735, -0.12776),
        Place("Paris", "France", 48.85661, 2.35222),
        Place("New York", "United States", 40.71278, -74.00594),
        Place("Tokyo", "Japan", 35.67620, 139.65031),
        Place("Sydney", "Australia", -33.86882, 151.20930),
    ]
}
