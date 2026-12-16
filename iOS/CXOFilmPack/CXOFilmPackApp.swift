import SwiftUI
import Darwin

@main
struct CXOFilmPackApp: App {
    @State private var model: EditorModel

    init() {
        // Configure LLVM OpenMP runtime before any LibRaw call executes.
        // Prevents busy-spin thread collisions, restricted-container affinity aborts,
        // and 512 KB secondary-thread stack overflows (especially under LiveContainer dlopen).
        setenv("OMP_WAIT_POLICY", "PASSIVE", 1)
        setenv("KMP_BLOCKTIME", "0", 1)
        setenv("KMP_AFFINITY", "disabled", 1)
        setenv("OMP_STACKSIZE", "2M", 0)
        if RuntimeEnvironment.isLiveContainer {
            setenv("CXO_LIVECONTAINER", "1", 1)
            setenv("OMP_NUM_THREADS", "1", 1)
        }
        ModelSpec.ensureExternalDirectoryExists()
        _model = State(initialValue: EditorModel())
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
        }
    }
}
