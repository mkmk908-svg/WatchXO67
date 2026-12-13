import SwiftUI

// MARK: - Сообщение по сети
struct NetPacket: Codable {
    let senderId: String
    let type: String // "join", "move", "reset", "sync"
    let index: Int?
    let symbol: String?
    let board: [String]?
    let turn: String?
}

// MARK: - Сетевой движок на встроенном WebSocket (работает через Wi-Fi и LTE)
@MainActor
final class OnlineGameManager: ObservableObject {
    @Published var roomCode: String = "777"
    @Published var mySymbol: String = "X"
    @Published var board: [String] = Array(repeating: "", count: 9)
    @Published var currentTurn: String = "X"
    @Published var winner: String = ""
    @Published var isConnected: Bool = false
    @Published var statusText: String = "Готов к игре"
    
    private var webSocket: URLSessionWebSocketTask?
    private let myId = UUID().uuidString
    private var pingTimer: Timer?
    
    private let winPatterns = [
        [0, 1, 2], [3, 4, 5], [6, 7, 8],
        [0, 3, 6], [1, 4, 7], [2, 5, 8],
        [0, 4, 8], [2, 4, 6]
    ]
    
    // Подключение к серверу комнаты
    func connect(as symbol: String) {
        disconnect()
        let cleanRoom = roomCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRoom.isEmpty else {
            statusText = "Введи код комнаты"
            return
        }
        
        mySymbol = symbol
        statusText = "Подключение..."
        
        guard let url = URL(string: "wss://ntfy.sh/watchxo_room_\(cleanRoom)/ws") else { return }
        
        let task = URLSession.shared.webSocketTask(with: url)
        self.webSocket = task
        task.resume()
        
        isConnected = true
        resetLocalBoard()
        receiveLoop()
        
        // Сообщаем комнате, что мы зашли (чтобы хост прислал текущую доску, если игра уже идёт)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.sendPacket(NetPacket(senderId: self.myId, type: "join", index: nil, symbol: symbol, board: nil, turn: nil))
        }
        
        // Поддерживаем соединение живым на часах
        pingTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.webSocket?.sendPing { _ in }
        }
    }
    
    func disconnect() {
        pingTimer?.invalidate()
        pingTimer = nil
        webSocket?.cancel(with: .goingAway, reason: nil)
        webSocket = nil
        isConnected = false
        statusText = "Готов к игре"
    }
    
    // Сделать ход
    func tapCell(at index: Int) {
        guard isConnected,
              index >= 0 && index < 9,
              board[index].isEmpty,
              currentTurn == mySymbol,
              winner.isEmpty else { return }
        
        applyMove(index: index, symbol: mySymbol)
        sendPacket(NetPacket(senderId: myId, type: "move", index: index, symbol: mySymbol, board: nil, turn: nil))
    }
    
    // Начать заново
    func requestReset() {
        guard isConnected else { return }
        resetLocalBoard()
        sendPacket(NetPacket(senderId: myId, type: "reset", index: nil, symbol: nil, board: nil, turn: nil))
    }
    
    private func resetLocalBoard() {
        board = Array(repeating: "", count: 9)
        currentTurn = "X"
        winner = ""
        updateStatus()
    }
    
    private func applyMove(index: Int, symbol: String) {
        guard index >= 0 && index < 9, board[index].isEmpty, winner.isEmpty else { return }
        board[index] = symbol
        winner = checkWinner()
        if winner.isEmpty {
            currentTurn = (symbol == "X") ? "O" : "X"
        }
        updateStatus()
    }
    
    private func checkWinner() -> String {
        for p in winPatterns {
            let a = board[p[0]], b = board[p[1]], c = board[p[2]]
            if !a.isEmpty && a == b && b == c { return a }
        }
        return board.contains("") ? "" : "Draw"
    }
    
    private func updateStatus() {
        if winner == "Draw" {
            statusText = "Ничья!"
        } else if !winner.isEmpty {
            statusText = (winner == mySymbol) ? "Ты победил!" : "Победил \(winner)"
        } else {
            statusText = (currentTurn == mySymbol) ? "Твой ход (\(mySymbol))" : "Ждём \(currentTurn)..."
        }
    }
    
    // Отправка JSON в комнату ntfy.sh
    private func sendPacket(_ packet: NetPacket) {
        let cleanRoom = roomCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let postURL = URL(string: "https://ntfy.sh/watchxo_room_\(cleanRoom)"),
              let jsonData = try? JSONEncoder().encode(packet) else { return }
        
        var request = URLRequest(url: postURL)
        request.httpMethod = "POST"
        request.httpBody = jsonData
        URLSession.shared.dataTask(with: request).resume()
    }
    
    // Чтение событий из комнаты в реальном времени
    private func receiveLoop() {
        webSocket?.receive { [weak self] result in
            Task { @MainActor in
                guard let self = self, self.isConnected else { return }
                
                switch result {
                case .success(let message):
                    if case .string(let text) = message {
                        self.handleIncomingText(text)
                    }
                    self.receiveLoop()
                    
                case .failure:
                    self.statusText = "Переподключение..."
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if self.isConnected {
                        self.connect(as: self.mySymbol)
                    }
                }
            }
        }
    }
    
    private func handleIncomingText(_ text: String) {
        guard let wrapperData = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: wrapperData) as? [String: Any],
              let event = json["event"] as? String, event == "message",
              let msgString = json["message"] as? String,
              let packetData = msgString.data(using: .utf8),
              let packet = try? JSONDecoder().decode(NetPacket.self, from: packetData) else { return }
        
        guard packet.senderId != myId else { return }
        
        switch packet.type {
        case "join":
            if mySymbol == "X" {
                sendPacket(NetPacket(senderId: myId, type: "sync", index: nil, symbol: nil, board: board, turn: currentTurn))
            }
        case "sync":
            if let syncedBoard = packet.board, syncedBoard.count == 9, let syncedTurn = packet.turn {
                self.board = syncedBoard
                self.currentTurn = syncedTurn
                self.winner = checkWinner()
                self.updateStatus()
            }
        case "move":
            if let idx = packet.index, let sym = packet.symbol {
                applyMove(index: idx, symbol: sym)
            }
        case "reset":
            resetLocalBoard()
        default:
            break
        }
    }
}

// MARK: - Интерфейс для Apple Watch и iPhone
struct ContentView: View {
    @StateObject private var game = OnlineGameManager()
    
    var body: some View {
        VStack(spacing: 6) {
            if !game.isConnected {
                Text("Онлайн X / O")
                    .font(.headline)
                
                TextField("Код комнаты", text: $game.roomCode)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 2)
                
                Button("Зайти за X") {
                    game.connect(as: "X")
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                
                Button("Зайти за O") {
                    game.connect(as: "O")
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            } else {
                HStack {
                    Text(game.statusText)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(statusColor)
                        .lineLimit(1)
                    
                    Spacer()
                    
                    Button {
                        game.disconnect()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 4)
                
                GeometryReader { geo in
                    let spacing: CGFloat = 5
                    let cellSize = max(28, (min(geo.size.width, geo.size.height) - spacing * 2) / 3)
                    
                    VStack(spacing: spacing) {
                        ForEach(0..<3, id: \.self) { row in
                            HStack(spacing: spacing) {
                                ForEach(0..<3, id: \.self) { col in
                                    let index = row * 3 + col
                                    let sym = game.board[index]
                                    let canTap = sym.isEmpty && game.currentTurn == game.mySymbol && game.winner.isEmpty
                                    
                                    Button {
                                        game.tapCell(at: index)
                                    } label: {
                                        Text(sym)
                                            .font(.system(size: sizeFont(cellSize), weight: .heavy, design: .rounded))
                                            .frame(width: cellSize, height: cellSize)
                                            .background(Color.gray.opacity(0.22))
                                            .foregroundColor(sym == "X" ? .cyan : .orange)
                                            .cornerRadius(8)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(!canTap)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                
                if !game.winner.isEmpty {
                    Button("Сыграть ещё") {
                        game.requestReset()
                    }
                    .font(.caption2)
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                }
            }
        }
        .padding(6)
    }
    
    private func sizeFont(_ cellSize: CGFloat) -> CGFloat {
        cellSize * 0.55
    }
    
    private var statusColor: Color {
        if game.winner == "Draw" { return .yellow }
        if !game.winner.isEmpty { return game.winner == game.mySymbol ? .green : .red }
        return game.currentTurn == game.mySymbol ? .green : .secondary
    }
}
