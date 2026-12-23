import MeterBar

/// The app target's own code: this entry point and `SparkleUpdateDriver`.
/// Everything else is in the `MeterBar` module (target `MeterBarCore`), which
/// the CLI and the tests link too.
@main
enum HostMain {
    static func main() {
        MeterBarMain.main { feedURLString in
            SparkleUpdateDriver(feedURLString: feedURLString)
        }
    }
}
