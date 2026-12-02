// TFTP Server — a native macOS GUI for the built-in TFTP service.
// Copyright (C) 2026 Jensy Leonardo Martínez Cruz
//
// This program is free software under the GNU General Public License v3.0
// or later. It comes with ABSOLUTELY NO WARRANTY. See the LICENSE file.

import Foundation

@MainActor
final class AppState: ObservableObject {
    /// Sin tope, `logEntries`/`transfers` crecerían sin límite durante toda
    /// la vida de la app — una sesión larga con muchas transferencias podría
    /// acumular decenas de miles de entradas, degradando el `List`/`Table`
    /// que las muestra. Pedido del usuario (2026-09-08): revisar que exista
    /// algún límite, no necesariamente un toggle para desactivar el log.
    ///
    /// Bug real encontrado en vivo (2026-09-08, tope bajado de 5000 a 500):
    /// `logEntries` es `@Published` — cada mutación en el sitio (`append`,
    /// `removeFirst`) pasa por el `_modify` sintetizado de Combine, que
    /// mantiene su propia copia retenida del valor "actual" para publicarla
    /// a quien esté suscrito. Eso hace que el arreglo deje de tener una
    /// referencia única en el momento de mutarlo, forzando a Swift a copiar
    /// el arreglo COMPLETO antes de aplicar el cambio (copy-on-write) — y
    /// después, al reemplazar la copia retenida por Combine, la anterior
    /// (ya sin más referencias) se destruye por completo, liberando cada
    /// `LogEntry` uno por uno. Confirmado con `sample`: con el tope en 5000,
    /// la pila del hilo principal mostraba cientos de miles de instancias en
    /// `_ContiguousArrayStorage.__deallocating_deinit` / `destroy for
    /// LogEntry`, sostenidas por minutos tras una sesión de pruebas con
    /// muchas transferencias — la app dejaba de responder y de mostrar su
    /// ventana por completo, forzando un Force Quit real. Este costo es por
    /// mutación, no por línea seguida — de ahí que agrupar líneas en un solo
    /// lote (`AppState.handleActivityLines`) no bastara por sí solo: cada
    /// lote seguía pagando el costo de copiar/destruir un arreglo de 5000
    /// elementos. Con el tope en 500 (10 veces más chico), ese costo baja
    /// proporcionalmente — el recorte real en cuánto scrollback queda
    /// visible en el Log Viewer es aceptable frente a dejar la app
    /// inutilizable.
    private static let maxLogEntries = 500
    private static let maxTransferHistory = 1000
    @Published var serverStatus: TFTPStatus = .unknown
    @Published var configuration: TFTPConfiguration {
        didSet { saveConfiguration() }
    }
    @Published var networkInterfaces: [NetworkInterface] = []
    @Published var selectedInterfaceID: String?
    @Published var transfers: [TFTPTransfer] = []
    @Published var lastError: TFTPServiceError?
    @Published var files: [FileEntry] = []
    @Published var logEntries: [LogEntry] = []
    @Published var workingPathPermissionsOK = true
    @Published var parentFolderPermissionsOK = true
    /// La carpeta (algún ancestro de `configuration.rootDirectory`, desde
    /// "/" hasta ella) a la que le falta el bit de ejecución para "otros" —
    /// ver `PathValidator.firstAncestorBlockingOtherTraversal`. `nil` cuando
    /// toda la cadena está bien. Casi siempre es la carpeta personal del
    /// usuario (`/Users/<usuario>`, `750` por defecto en macOS) cuando la
    /// carpeta TFTP elegida vive dentro de ella.
    @Published var ancestorBlockingTraversal: URL?
    /// Una entrada por proceso `tftpd` real actualmente en curso — el daemon
    /// nativo sí atiende múltiples clientes en paralelo (confirmado en vivo,
    /// 2026-09-07), así que la app debe poder mostrarlos todos, no solo el
    /// último detectado. Keyed por PID (ver `TransferProgress.pid`).
    @Published var activeTransfers: [Int32: TransferProgress] = [:]
    /// `true` cuando, al arrancar, se detecta que el servidor ya estaba
    /// corriendo desde una sesión anterior que no cerró limpiamente (p. ej.
    /// Force Quit / kill -9, que no permite ejecutar ningún código de
    /// limpieza — ver AppDelegate). Bloquea el uso de la app hasta que el
    /// usuario autorice detenerlo, por decisión explícita del usuario
    /// (2026-09-04): nunca continuar en silencio con un daemon huérfano.
    @Published var isBlockedByOrphanedServer = false
    /// Se activa justo después de elegir una carpeta nueva con "Change Path"
    /// si esa carpeta (o su padre) tiene un problema de permisos — en vez de
    /// depender de que el usuario mire la barra de estado inferior. Pedido
    /// del usuario (2026-09-08) tras ver un caso confuso: cambiar de ruta
    /// con el servidor ya corriendo deja "Running" (el daemon sigue sirviendo
    /// la carpeta ANTERIOR hasta un Stop/Start) al lado de "Fix needed" (ya
    /// describiendo la carpeta nueva) — sin este aviso, es fácil no notar el
    /// problema hasta intentar reiniciar el servidor.
    @Published var isShowingPermissionsNeededPrompt = false

    private let serviceController: TFTPServiceController
    private let networkMonitor = NetworkMonitor()
    private let fileSystemService = FileSystemService()
    private let logStreamMonitor = LogStreamMonitor()
    private var trackingTasks: [Int32: Task<Void, Never>] = [:]
    private var lastSpeedSamples: [Int32: (bytes: Int64, date: Date)] = [:]
    /// Último conteo de bytes visto por PID — permite resolver la dirección
    /// al finalizar cuando la transferencia terminó antes de que
    /// `updateTransfer` alcanzara a verla cruzar el umbral normal (ver
    /// `finalizeTransfer`).
    private var lastByteCounts: [Int32: NetworkByteMonitor.ByteCounts] = [:]
    /// Índices de líneas del archivo de captura de IP (ver
    /// `ClientIPCaptureService`) que ya se emparejaron con una transferencia.
    /// Se empareja por cercanía de timestamp, no por orden de llegada: una
    /// petición que falla al instante deja su línea sin consumir, y con un
    /// emparejamiento FIFO la siguiente transferencia (de otro cliente)
    /// heredaría esa IP equivocada.
    private var consumedClientIPIndexes = Set<Int>()
    /// Ver `handleActivityLines`/`flushPendingLogEntries` para el bug real
    /// que motiva acumular aquí en vez de publicar directamente a
    /// `logEntries` por cada lote de líneas del pipe.
    private var pendingLogEntries: [LogEntry] = []
    private var logFlushTask: Task<Void, Never>?

    private enum DefaultsKey {
        static let rootPath = "rootDirectoryPath"
        static let clientIPCapture = "clientIPCaptureEnabled"
    }

    private let defaults: UserDefaults

    init(
        serviceController: TFTPServiceController = TFTPServiceController(service: NativeTFTPService()),
        defaults: UserDefaults = .standard
    ) {
        self.serviceController = serviceController
        self.defaults = defaults
        self.configuration = Self.loadConfiguration(from: defaults)
        log(.application, "TFTP Server launched")
    }

    /// La carpeta guardada solo se reutiliza si sigue siendo una raíz válida
    /// (existe y pasa `PathValidator`); si fue borrada o movida, se vuelve al
    /// valor por defecto en vez de arrancar apuntando a algo inexistente.
    private static func loadConfiguration(from defaults: UserDefaults) -> TFTPConfiguration {
        var config = TFTPConfiguration.conservativeDefault
        if let path = defaults.string(forKey: DefaultsKey.rootPath) {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if PathValidator.isValidRoot(url) {
                config.rootDirectory = url
            }
        }
        if defaults.object(forKey: DefaultsKey.clientIPCapture) != nil {
            config.isClientIPCaptureEnabled = defaults.bool(forKey: DefaultsKey.clientIPCapture)
        }
        return config
    }

    private func saveConfiguration() {
        defaults.set(configuration.rootDirectory.path, forKey: DefaultsKey.rootPath)
        defaults.set(configuration.isClientIPCaptureEnabled, forKey: DefaultsKey.clientIPCapture)
    }

    /// Progreso combinado de todas las descargas de esta sesión (en curso o
    /// ya completadas, mientras sigan visibles sin descartar) con tamaño
    /// conocido — subidas se excluyen: no hay total confiable que sumar (ver
    /// PROJECT.md sección 49). `nil` si no hay ninguna descarga con tamaño
    /// conocido.
    ///
    /// Incluye completadas a propósito (no solo `.inProgress`): si se
    /// excluyeran, el % global "retrocedería" cada vez que una descarga
    /// termina (el numerador y denominador perderían sus bytes de golpe) en
    /// vez de avanzar de forma acumulativa — bug real reportado en vivo
    /// (2026-09-07) con 2 descargas simultáneas.
    var globalDownloadFraction: Double? {
        let downloads = activeTransfers.values.filter {
            $0.direction == .download && $0.totalBytes != nil
                && ($0.status == .inProgress || $0.status == .completed)
        }
        guard !downloads.isEmpty else { return nil }
        let totalBytes = downloads.reduce(0) { $0 + ($1.totalBytes ?? 0) }
        guard totalBytes > 0 else { return nil }
        let transferredBytes = downloads.reduce(0) { $0 + $1.transferredBytes }
        return min(1.0, Double(transferredBytes) / Double(totalBytes))
    }

    /// Subidas activas o completadas: sin porcentaje (no hay total confiable
    /// — ver PROJECT.md sección 49), pero sí un conteo y total de bytes
    /// recibidos, para no dejarlas completamente invisibles frente a las
    /// descargas.
    var uploadsSummary: (count: Int, totalBytesReceived: Int64)? {
        let uploads = activeTransfers.values.filter {
            $0.direction == .upload && ($0.status == .inProgress || $0.status == .completed)
        }
        guard !uploads.isEmpty else { return nil }
        return (uploads.count, uploads.reduce(0) { $0 + $1.transferredBytes })
    }

    /// Transferencias agrupadas por dirección, para los paneles separados de
    /// Descargas y Subidas — feedback del usuario (2026-09-07): "para carga
    /// una ventana y para descarga otra". `nil` = todavía "Detecting…"
    /// (normalmente dura una fracción de segundo).
    var downloadTransfers: [TransferProgress] {
        activeTransfers.values.filter { $0.direction == .download }.sorted { $0.startDate < $1.startDate }
    }

    var uploadTransfers: [TransferProgress] {
        activeTransfers.values.filter { $0.direction == .upload }.sorted { $0.startDate < $1.startDate }
    }

    var detectingTransfers: [TransferProgress] {
        activeTransfers.values.filter { $0.direction == nil }.sorted { $0.startDate < $1.startDate }
    }

    /// Un solo botón por panel para descartar todas las transferencias ya
    /// terminadas de esa dirección (completadas/canceladas/fallidas) de una
    /// vez, en vez de un "Done" por tarjeta — feedback del usuario
    /// (2026-09-07). `direction: nil` cubre las que nunca llegaron a
    /// resolverse (caso raro).
    func dismissAllFinishedTransfers(direction: TransferDirection?) {
        for (pid, transfer) in activeTransfers where transfer.direction == direction && transfer.status != .inProgress {
            dismissTransfer(pid: pid)
        }
    }

    func refreshAll() async {
        await refreshStatus()
        refreshNetworkInterfaces()
        refreshFiles()
        refreshPermissions()
    }

    /// Debe llamarse una sola vez al arrancar la app, antes de cualquier
    /// interacción del usuario.
    func checkForOrphanedServerAtLaunch() async {
        await refreshStatus()
        if serverStatus == .running {
            isBlockedByOrphanedServer = true
        }
    }

    /// El usuario autorizó detener el daemon huérfano detectado al arrancar.
    /// Si falla (canceló el diálogo de autorización), la app sigue bloqueada
    /// para que decida de nuevo — nunca continúa en silencio.
    func resolveOrphanedServer() async {
        await stop()
        if serverStatus != .running {
            isBlockedByOrphanedServer = false
        }
    }

    func refreshStatus() async {
        serverStatus = await serviceController.status()
    }

    func refreshNetworkInterfaces() {
        networkInterfaces = networkMonitor.currentInterfaces()
        if selectedInterfaceID == nil {
            selectedInterfaceID = networkInterfaces.first?.id
        }
    }

    func refreshFiles() {
        ensureRootDirectoryExists()
        files = fileSystemService.listEntries(in: configuration.rootDirectory)
    }

    func refreshPermissions() {
        workingPathPermissionsOK = fileSystemService.hasAppropriatePermissions(configuration.rootDirectory)
        let parent = configuration.rootDirectory.deletingLastPathComponent()
        parentFolderPermissionsOK = fileSystemService.hasAppropriatePermissions(parent)
        ancestorBlockingTraversal = PathValidator.firstAncestorBlockingOtherTraversal(configuration.rootDirectory)
    }

    /// Botón "Fix" junto a "Working path permissions" — feedback del usuario
    /// (2026-09-07): "esto siempre me ha aparecido OK, pero debe quedar que
    /// cuando no, haya un botón que solucione eso, igual que el Start del
    /// server". Solo agrega el bit de lectura/ejecución faltante para el
    /// dueño; no requiere autorización porque la app corre como el usuario
    /// actual y solo toca carpetas que ya le pertenecen.
    func repairWorkingPathPermissions() {
        guard fileSystemService.repairPermissions(configuration.rootDirectory) else {
            lastError = .permissionsRepairFailed
            return
        }
        refreshPermissions()
        dismissPermissionsPromptIfResolved()
    }

    /// Mismo botón, para "Parent folder permissions".
    func repairParentFolderPermissions() {
        let parent = configuration.rootDirectory.deletingLastPathComponent()
        guard fileSystemService.repairPermissions(parent) else {
            lastError = .permissionsRepairFailed
            return
        }
        refreshPermissions()
        dismissPermissionsPromptIfResolved()
    }

    /// Botón "Fix" para `ancestorBlockingTraversal` — ver
    /// `PathValidator.firstAncestorBlockingOtherTraversal` para el bug real
    /// que esto corrige: `tftpd`, corriendo como `nobody` tras bajar sus
    /// propios privilegios, no puede atravesar esa carpeta para llegar a la
    /// carpeta TFTP elegida. Solo agrega el bit de ejecución para "otros"
    /// (`o+x`) — nunca lectura ni escritura — así que no expone el contenido
    /// de esa carpeta, solo permite "pasar a través" de ella. No requiere
    /// autorización porque el usuario ya es dueño de esa carpeta (falla sin
    /// hacer nada si no lo es).
    func repairAncestorTraversal() {
        guard let ancestor = ancestorBlockingTraversal else { return }
        guard fileSystemService.repairOtherTraversal(on: ancestor) else {
            lastError = .permissionsRepairFailed
            return
        }
        refreshPermissions()
        dismissPermissionsPromptIfResolved()
    }

    private func dismissPermissionsPromptIfResolved() {
        if workingPathPermissionsOK, parentFolderPermissionsOK, ancestorBlockingTraversal == nil {
            isShowingPermissionsNeededPrompt = false
        }
    }

    /// Bug real encontrado en vivo (2026-09-08): cambiar la carpeta con el
    /// servidor ya corriendo aceptaba el cambio en `configuration` sin
    /// avisar que no tiene efecto real hasta un Stop/Start — el daemon ya
    /// cargado sigue sirviendo la carpeta ANTERIOR. La UI mostraba la ruta
    /// nueva como si ya aplicara, dando la impresión de un cambio que en
    /// realidad no había ocurrido todavía. En vez de intentar reiniciar el
    /// daemon en silencio aquí (heredaría el mismo problema de
    /// autorización que Start/Stop, sin que el usuario lo pida), se bloquea
    /// el cambio y se exige detener el servidor primero.
    func changeRootDirectory(to url: URL) {
        guard serverStatus != .running else {
            lastError = .cannotChangePathWhileRunning
            return
        }
        guard PathValidator.isValidRoot(url) else {
            lastError = .rootDirectoryInvalid
            return
        }
        configuration.rootDirectory = url
        log(.application, "TFTP root changed to \(url.path)")
        refreshFiles()
        refreshPermissions()
        if !workingPathPermissionsOK || !parentFolderPermissionsOK || ancestorBlockingTraversal != nil {
            isShowingPermissionsNeededPrompt = true
        }
    }

    func createEmptyFile(named name: String) {
        let destination = configuration.rootDirectory.appendingPathComponent(name)
        let created = FileManager.default.createFile(atPath: destination.path, contents: Data())
        log(.application, created ? "Created file \(name)" : "Failed to create file \(name)")
        refreshFiles()
    }

    /// El usuario pidió (2026-09-08) que el servidor no pueda arrancar
    /// mientras la carpeta TFTP o su padre tengan un problema de permisos
    /// sin resolver — en vez de arrancar igual y fallar de forma menos
    /// clara más adelante (o servir desde una carpeta a medio verificar).
    func start() async {
        refreshPermissions()
        guard workingPathPermissionsOK, parentFolderPermissionsOK else {
            lastError = .permissionsMustBeFixedFirst
            return
        }
        if ancestorBlockingTraversal != nil {
            isShowingPermissionsNeededPrompt = true
            lastError = .permissionsMustBeFixedFirst
            return
        }

        do {
            // `AppState.configuration` (root elegido con "Change Path", flags
            // de Settings) vive solo aquí — el actor `NativeTFTPService`
            // tiene su propia copia interna que nunca se actualizaba (bug
            // real encontrado 2026-09-07 al probar "Allow uploads": el
            // toggle no tenía ningún efecto porque nunca llegaba al servicio,
            // que seguía generando el plist con su config por defecto).
            try await serviceController.updateConfiguration(configuration)
            try await serviceController.start()
            log(.application, "Server started")
            consumedClientIPIndexes.removeAll()
            logStreamMonitor.start { [weak self] lines in
                self?.handleActivityLines(lines)
            }
        } catch let error as TFTPServiceError {
            lastError = error
            log(.application, "Start failed: \(error.userFacingMessage)")
        } catch {
            lastError = .unknown
        }
        await refreshStatus()
    }

    func stop() async {
        logStreamMonitor.stop()
        trackingTasks.values.forEach { $0.cancel() }
        trackingTasks.removeAll()
        do {
            try await serviceController.stop()
            log(.application, "Server stopped")
        } catch let error as TFTPServiceError {
            lastError = error
            log(.application, "Stop failed: \(error.userFacingMessage)")
        } catch {
            lastError = .unknown
        }
        await refreshStatus()
    }

    /// Ícono de toggle pedido por el usuario (2026-09-08) para "Show client
    /// IP". Si el servidor ya está corriendo, aplicar el cambio requiere
    /// reiniciarlo — eso sí pide su propia autorización (inevitable, pero
    /// solo en ese caso puntual; activarlo antes de Start no pide nada
    /// aparte de la autorización normal de Start).
    func toggleClientIPCapture() async {
        configuration.isClientIPCaptureEnabled.toggle()
        guard serverStatus == .running else { return }

        // `serviceController.restart()` combina detener y arrancar en una
        // sola autorización (ver `NativeTFTPService.restart`) — antes esto
        // llamaba `stop()` + `start()` por separado, pidiendo la
        // contraseña/Touch ID dos veces (bug real reportado en vivo,
        // 2026-09-08). El resto replica lo que esos dos métodos hacían por
        // su cuenta (detener el sondeo de transferencias, reiniciar el
        // stream de logs).
        logStreamMonitor.stop()
        trackingTasks.values.forEach { $0.cancel() }
        trackingTasks.removeAll()

        do {
            try await serviceController.updateConfiguration(configuration)
            try await serviceController.restart()
            log(.application, "Server restarted to apply Show Client IP")
            consumedClientIPIndexes.removeAll()
            logStreamMonitor.start { [weak self] lines in
                self?.handleActivityLines(lines)
            }
        } catch let error as TFTPServiceError {
            lastError = error
            log(.application, "Restart failed: \(error.userFacingMessage)")
        } catch {
            lastError = .unknown
        }
        await refreshStatus()
    }

    func cancelTransfer(pid: Int32) async {
        guard activeTransfers[pid] != nil else { return }
        trackingTasks[pid]?.cancel()
        await ProcessKiller.kill(pid: pid)
        activeTransfers[pid]?.status = .cancelled
        activeTransfers[pid]?.endDate = Date()
        archiveTransfer(pid: pid)
    }

    func dismissTransfer(pid: Int32) {
        activeTransfers[pid] = nil
        trackingTasks[pid] = nil
        lastSpeedSamples[pid] = nil
        lastByteCounts[pid] = nil
    }

    private func ensureRootDirectoryExists() {
        try? FileManager.default.createDirectory(
            at: configuration.rootDirectory,
            withIntermediateDirectories: true
        )
    }

    private func log(_ source: LogSource, _ message: String) {
        logEntries.append(LogEntry(date: Date(), source: source, message: message))
        if logEntries.count > Self.maxLogEntries {
            logEntries.removeFirst(logEntries.count - Self.maxLogEntries)
        }
    }

    /// Bug real encontrado en vivo (2026-09-08), en dos etapas — cada una
    /// solo visible después de arreglar la anterior y volver a probar bajo
    /// carga sostenida (varias rondas de transferencias encadenadas sin
    /// pausa, no solo una):
    ///
    /// 1. Mutar `logEntries` (una mutación de `Array` completa, con posible
    ///    copia) una vez POR LÍNEA recibida de `LogStreamMonitor` saturaba
    ///    el hilo principal en cuanto `tftpd` generaba mucho volumen de
    ///    debug (ver comentario en `LogStreamMonitor.start`). Agrupar en un
    ///    solo lote por lectura (`append(contentsOf:)` + un recorte) redujo
    ///    esto, pero no lo eliminó del todo.
    /// 2. Con el lote ya agrupado, `sample` seguía mostrando el hilo
    ///    principal atascado — esta vez dentro de
    ///    `ObservableObjectPublisher.send()` / SwiftUI, no en el propio
    ///    `Array`: cada publicación de `@Published logEntries` obliga a
    ///    SwiftUI a re-evaluar las vistas suscritas (el Log Viewer). Bajo
    ///    varias rondas de transferencias encadenadas sin pausa, las
    ///    publicaciones llegan más rápido de lo que SwiftUI logra
    ///    procesarlas, y el atraso se acumula sin límite — memoria y CPU
    ///    subiendo sin parar, la app dejando de responder por completo (a
    ///    diferencia del bug anterior, que sí se resolvía solo en unos
    ///    segundos, este NO se recuperaba, requiriendo Force Quit real).
    ///
    /// La detección de transferencias (`handleTransferDetection`, barata,
    /// ya con el filtro de substring antes del regex) sigue corriendo de
    /// inmediato por línea — solo lo que llega al arreglo `@Published`
    /// visible se acumula en `pendingLogEntries` y se publica en lotes a
    /// una frecuencia fija (`flushPendingLogEntries`, cada ~200ms), en vez
    /// de una vez por cada lote de líneas del pipe. Esto desacopla "qué tan
    /// rápido llegan las líneas" de "qué tan seguido tiene que redibujar
    /// SwiftUI" — la tasa de publicación queda acotada sin importar cuánto
    /// genere `tftpd`.
    private func handleActivityLines(_ lines: [String]) {
        guard !lines.isEmpty else { return }

        for line in lines where !LogStreamMonitor.isPreamble(line) {
            pendingLogEntries.append(LogEntry(date: Date(), source: .system, message: line))
            handleTransferDetection(in: line)
        }
        ensureLogFlushLoopRunning()
    }

    private func flushPendingLogEntries() {
        guard !pendingLogEntries.isEmpty else { return }
        logEntries.append(contentsOf: pendingLogEntries)
        pendingLogEntries.removeAll(keepingCapacity: true)
        if logEntries.count > Self.maxLogEntries {
            logEntries.removeFirst(logEntries.count - Self.maxLogEntries)
        }
    }

    private func ensureLogFlushLoopRunning() {
        guard logFlushTask == nil else { return }
        logFlushTask = Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self else { return }
                self.flushPendingLogEntries()
            }
        }
    }

    private func handleTransferDetection(in line: String) {
        guard let event = TransferActivityParser.parse(line: line) else { return }
        switch event {
        case .filenameDetected(let pid, let filename):
            startTrackingTransfer(pid: pid, filename: filename, knownDirection: nil)
        case .requestAccepted(let pid, let filename, let isWrite):
            startTrackingTransfer(pid: pid, filename: filename, knownDirection: isWrite ? .upload : .download)
        case .requestRejected(let pid, let filename, let isWrite, let reason):
            recordRejectedRequest(pid: pid, filename: filename, isWrite: isWrite, reason: reason)
        }
    }

    /// Ventura: `tftpd` rechazó la petición al instante. Se muestra como
    /// fallida con el motivo, igual que la base marca las peticiones que
    /// fallan al instante — pero aquí el motivo viene del propio log de
    /// `tftpd`, no hay que deducirlo (en este formato la línea de una
    /// petición aceptada solo aparece cuando fue válida).
    private func recordRejectedRequest(pid: Int32, filename: String, isWrite: Bool, reason: String) {
        guard activeTransfers[pid] == nil else { return }
        let message: String
        switch (reason, isWrite) {
        case ("File not found", false):
            message = "Request failed — file not found"
        case ("File not found", true):
            message = "Request failed — uploads need an existing file writable by everyone"
        case (_, false):
            message = "Request failed — the file isn't readable by everyone"
        default:
            message = "Request failed — the file isn't writable by everyone"
        }
        let now = Date()
        activeTransfers[pid] = TransferProgress(
            pid: pid,
            filename: filename,
            startDate: now,
            endDate: now,
            direction: nil,
            totalBytes: nil,
            transferredBytes: 0,
            speedBytesPerSecond: nil,
            status: .failed(message),
            clientIP: nextCapturedClientIP(near: now)
        )
        guard activeTransfers[pid]?.clientIP == nil, configuration.isClientIPCaptureEnabled else {
            archiveTransfer(pid: pid)
            return
        }
        // Hallado en vivo (2026-12-01): la línea de captura de IP se escribe
        // unos milisegundos después de la del log de `tftpd`, y una petición
        // rechazada no tiene el sondeo repetido que sí tienen las
        // transferencias normales (ver `updateTransfer`) — con un solo
        // intento, la IP se perdía en las descargas rechazadas. Se reintenta
        // ~1s antes de archivar el registro en el historial.
        Task { [weak self] in
            for _ in 0..<8 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard let self, self.activeTransfers[pid] != nil else { return }
                if let ip = self.nextCapturedClientIP(near: now) {
                    self.activeTransfers[pid]?.clientIP = ip
                    break
                }
            }
            self?.archiveTransfer(pid: pid)
        }
    }

    /// `knownDirection` solo llega con el formato de log de Ventura, que sí
    /// distingue lectura de escritura. Hallado en vivo (2026-12-01): sin
    /// esto, una subida diminuta que termina antes de la primera muestra de
    /// bytes caía en el respaldo "el archivo ya existía → es una descarga" y
    /// aparecía como Download en el historial — pero este `tftpd` solo acepta
    /// subidas a un archivo que YA existe, así que ese respaldo siempre da
    /// el resultado equivocado para ellas.
    private func startTrackingTransfer(pid: Int32, filename: String, knownDirection: TransferDirection?) {
        guard activeTransfers[pid] == nil else { return }

        let fileURL = configuration.rootDirectory.appendingPathComponent(filename)
        let knownDownloadSize = fileSystemService.fileSize(at: fileURL)

        activeTransfers[pid] = TransferProgress(
            pid: pid,
            filename: filename,
            startDate: Date(),
            endDate: nil,
            direction: knownDirection,
            totalBytes: knownDirection == .upload ? nil : knownDownloadSize,
            transferredBytes: 0,
            speedBytesPerSecond: nil,
            status: .inProgress,
            clientIP: nextCapturedClientIP(near: Date())
        )

        trackTransfer(pid: pid, knownDownloadSize: knownDownloadSize)
    }

    /// Empareja una transferencia con la línea de captura no consumida cuyo
    /// timestamp esté más cerca de `date` (máx. 2s). `nil` si la captura no
    /// está activa o aún no hay una línea que corresponda (puede escribirse
    /// unos milisegundos después de detectar el nombre de archivo).
    private func nextCapturedClientIP(near date: Date) -> String? {
        guard configuration.isClientIPCaptureEnabled else { return nil }
        let lines = ClientIPCaptureService.readCapturedLines()
        var best: (index: Int, distance: TimeInterval)?
        for (index, line) in lines.enumerated() where !consumedClientIPIndexes.contains(index) {
            guard let timestamp = ClientIPCaptureService.timestamp(of: line, near: date) else { continue }
            let distance = abs(timestamp.timeIntervalSince(date))
            if distance <= 2, distance < (best?.distance ?? .infinity) {
                best = (index, distance)
            }
        }
        guard let best else { return nil }
        consumedClientIPIndexes.insert(best.index)
        return ClientIPCaptureService.parseSourceIP(from: lines[best.index])
    }

    /// Fuente única de verdad para una transferencia activa: progreso real,
    /// dirección y fin, todo leído de `nettop` (bytes reales enviados/
    /// recibidos por ESE proceso específico). `tftpd` no expone esto por log
    /// ni API — verificado en vivo (2026-09-05). RRQ (descarga) = tftpd
    /// envía datos → `bytesOut` grande; WRQ (subida) = tftpd recibe datos →
    /// `bytesIn` grande. Una tarea independiente por PID permite trackear
    /// transferencias simultáneas de verdad (confirmado en vivo,
    /// 2026-09-07: dos `tftpd` corriendo a la vez sirviendo archivos
    /// distintos).
    ///
    /// Bug real encontrado en vivo (2026-09-08): terminar la tarea cuando
    /// `NetworkByteMonitor.byteCounts` deja de devolver datos asumía que
    /// eso solo pasa cuando el proceso murió — pero con `tftpd` corriendo
    /// como root (ver `NativeTFTPService.plistContents`), `nettop -p <pid>`
    /// puede seguir devolviendo *algo* que pasa el parseo mucho después de
    /// que ese PID específico ya no existe. Confirmado en vivo tras una
    /// sesión larga de pruebas: transferencias quedaron "Detecting" con el
    /// cronómetro subiendo por más de 3 minutos sin que hubiera un solo
    /// `tftpd` vivo — cada tarea huérfana seguía lanzando un `nettop` nuevo
    /// cada 150ms para siempre, acumulándose con las de pruebas anteriores
    /// hasta saturar el hilo principal (100% CPU sostenido, ventana sin
    /// responder). `ProcessLiveness.isAlive` pregunta directamente al
    /// kernel si el PID existe (`kill(pid, 0)`, sin enviar ninguna señal
    /// real) — es la única señal de "terminó" en la que se puede confiar
    /// aquí; los datos de `nettop` ahora son solo progreso "best effort"
    /// mientras el proceso sigue vivo, nunca la condición de salida.
    private func trackTransfer(pid: Int32, knownDownloadSize: Int64?) {
        trackingTasks[pid]?.cancel()
        trackingTasks[pid] = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard ProcessLiveness.isAlive(pid: pid) else {
                    self.finalizeTransfer(pid: pid, knownDownloadSize: knownDownloadSize)
                    return
                }
                if let counts = await NetworkByteMonitor.byteCounts(forPID: pid) {
                    self.updateTransfer(pid: pid, counts: counts, knownDownloadSize: knownDownloadSize)
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
    }

    private func updateTransfer(pid: Int32, counts: NetworkByteMonitor.ByteCounts, knownDownloadSize: Int64?) {
        lastByteCounts[pid] = counts
        guard var transfer = activeTransfers[pid], transfer.status == .inProgress else { return }

        // La línea de captura de IP puede escribirse unos milisegundos
        // después de que ya se detectó el nombre de archivo (buffering de
        // `tcpdump`) — reintentar en los primeros ciclos de sondeo (cada
        // 150ms) en vez de conformarse con el intento único al crear la
        // transferencia.
        if transfer.clientIP == nil, configuration.isClientIPCaptureEnabled {
            transfer.clientIP = nextCapturedClientIP(near: transfer.startDate)
        }

        if transfer.direction == nil {
            if counts.bytesOut > 4096, counts.bytesOut > counts.bytesIn * 2 {
                transfer.direction = .download
            } else if counts.bytesIn > 4096, counts.bytesIn > counts.bytesOut * 2 {
                transfer.direction = .upload
            }
        }

        switch transfer.direction {
        case .download:
            transfer.transferredBytes = counts.bytesOut
            transfer.totalBytes = knownDownloadSize
        case .upload:
            transfer.transferredBytes = counts.bytesIn
            // `totalBytes` was seeded at creation with the TARGET file's
            // pre-existing size (only meaningful for downloads) before the
            // direction was known — must be cleared here, or an upload to a
            // non-empty existing file shows a fabricated, meaningless
            // percentage against the OLD content's size instead of no
            // percentage at all. Bug found in vivo, 2026-09-07: an upload
            // legitimately showed "100%" purely by size coincidence with a
            // leftover target file from a prior test run.
            transfer.totalBytes = nil
        case nil:
            break
        }

        let now = Date()
        if let last = lastSpeedSamples[pid] {
            let elapsed = now.timeIntervalSince(last.date)
            if elapsed > 0 {
                let deltaBytes = transfer.transferredBytes - last.bytes
                transfer.speedBytesPerSecond = Double(deltaBytes) / elapsed
            }
        }
        lastSpeedSamples[pid] = (transfer.transferredBytes, now)

        activeTransfers[pid] = transfer
    }

    /// El proceso `tftpd` de esta sesión (socket-activated, uno por
    /// transferencia) desapareció — es la única señal de "terminó" que
    /// tenemos.
    ///
    /// Transferencias por localhost pueden terminar en menos de un ciclo de
    /// sondeo (150ms) sin que `updateTransfer` haya visto nunca un conteo que
    /// cruzara el umbral de dirección — quedarían atrapadas para siempre en
    /// el panel "Detecting" (bug real encontrado en vivo, 2026-09-07, con 3
    /// subidas de ~1GB terminando en <1s). Si eso pasa, se resuelve aquí con
    /// el último conteo conocido, sin exigir el margen de 2x — al terminar el
    /// proceso, cualquier byte movido ya identifica la dirección real.
    ///
    /// Bug real encontrado en vivo (2026-09-08, portado desde la versión
    /// base): con 50 transferencias de archivos diminutos (21 bytes)
    /// seguidas, TODAS quedaron atascadas para siempre en el panel
    /// "Detecting" — nunca se resolvió su dirección. La causa: un archivo tan
    /// pequeño se transfiere y el proceso `tftpd` termina antes de que el
    /// primer sondeo de `nettop` (cada 150ms en `trackTransfer`) alcance a
    /// tomar una sola muestra, así que `lastByteCounts[pid]` nunca se llena
    /// — el respaldo de arriba (que compara bytesOut/bytesIn) no tiene con
    /// qué trabajar. Segundo respaldo: si el archivo ya existía en el TFTP
    /// root al detectar la transferencia (`knownDownloadSize` no nulo), es
    /// casi seguro una descarga — nadie pide leer un archivo por su nombre
    /// para luego escribirlo con ese mismo comando.
    private func finalizeTransfer(pid: Int32, knownDownloadSize: Int64? = nil) {
        guard var transfer = activeTransfers[pid], transfer.status == .inProgress else { return }

        if transfer.direction == nil, let counts = lastByteCounts[pid], counts.bytesOut != counts.bytesIn {
            if counts.bytesOut > counts.bytesIn {
                transfer.direction = .download
                transfer.transferredBytes = counts.bytesOut
            } else {
                transfer.direction = .upload
                transfer.transferredBytes = counts.bytesIn
                transfer.totalBytes = nil // ver nota en `updateTransfer`
            }
        }

        // Sin dirección y sin ninguna muestra de bytes: o la petición falló
        // al instante (archivo inexistente, o existente pero no legible por
        // `tftpd`), o fue una transferencia diminuta que ya terminó. Antes
        // ambos casos se marcaban "Completed" — un falso éxito cuando la
        // petición en realidad falló.
        var requestFailure: String?
        if transfer.direction == nil {
            if let knownDownloadSize {
                let fileURL = configuration.rootDirectory.appendingPathComponent(transfer.filename)
                if fileSystemService.isPubliclyReadable(at: fileURL) {
                    transfer.direction = .download
                    transfer.transferredBytes = knownDownloadSize
                    transfer.totalBytes = knownDownloadSize
                } else {
                    requestFailure = "Request failed — the file isn't readable by everyone"
                }
            } else {
                requestFailure = "Request failed — file not found"
            }
        }

        // Antes todo proceso que terminaba se marcaba "Completed", aunque el
        // cliente hubiera abortado a la mitad. Para descargas el total es
        // conocido, así que si la última muestra de bytes queda claramente
        // por debajo se marca como incompleta. La tolerancia cubre que esa
        // muestra puede tener hasta ~un ciclo de sondeo de retraso respecto
        // al final real (2% del total o 1s de velocidad, lo que sea mayor).
        // Subidas no se pueden evaluar: no hay total confiable.
        var incompletePercent: Int?
        if transfer.direction == .download,
           let total = transfer.totalBytes, total > 0,
           let counts = lastByteCounts[pid] {
            let tolerance = max(Double(total) * 0.02, transfer.speedBytesPerSecond ?? 0) + 1_048_576
            if Double(counts.bytesOut) + tolerance < Double(total) {
                incompletePercent = Int(Double(counts.bytesOut) / Double(total) * 100)
                transfer.transferredBytes = counts.bytesOut
            }
        }

        if transfer.direction == .upload, transfer.transferredBytes == 0,
           let written = fileSystemService.fileSize(at: configuration.rootDirectory.appendingPathComponent(transfer.filename)),
           written > 0 {
            // Una subida diminuta puede terminar sin ninguna muestra de
            // bytes; el archivo destino ya tiene su tamaño final en disco.
            transfer.transferredBytes = written
        }

        if transfer.clientIP == nil {
            transfer.clientIP = nextCapturedClientIP(near: transfer.startDate)
        }

        transfer.endDate = Date()
        if let requestFailure {
            transfer.status = .failed(requestFailure)
        } else if let incompletePercent {
            transfer.status = .failed("Incomplete — only \(incompletePercent)% was sent")
        } else {
            transfer.status = .completed
            if transfer.direction == .download, let total = transfer.totalBytes {
                transfer.transferredBytes = total
            }
        }
        activeTransfers[pid] = transfer
        lastByteCounts[pid] = nil
        archiveTransfer(pid: pid)
    }

    private func archiveTransfer(pid: Int32) {
        guard let transfer = activeTransfers[pid] else { return }
        let record = TFTPTransfer(
            date: transfer.startDate,
            clientAddress: transfer.clientIP,
            filename: transfer.filename,
            direction: transfer.direction,
            size: transfer.totalBytes ?? transfer.transferredBytes,
            status: transfer.status,
            duration: transfer.elapsedSeconds
        )
        transfers.insert(record, at: 0)
        if transfers.count > Self.maxTransferHistory {
            transfers.removeLast(transfers.count - Self.maxTransferHistory)
        }
    }
}
