//
//  PPU.swift
//  StNesEmu
//
//  Created by paraches on 2018/11/23.
//  Copyright © 2018年 paraches lifestyle lab. All rights reserved.
//

import Foundation

class PPU: NSObject {
    struct PPUConfig {
        let isHorizontalMirror: Bool
    }
    
    typealias Sprite = [UInt8]
    
    struct SpriteWithAttribute {
        var sprite: Sprite
        var x: Byte
        var y: Byte
        var attr: Byte
        var spriteID: Byte
        var height: Int = 8
    }
    
    struct Tile {
        let sprite: Sprite
        let paletteId: Byte
        let scrollX: Byte
        let scrollY: Byte
    }
    
    struct RenderingData {
        let palette: Palette.PaletteRAM
        let background: [Tile]?
        let sprites: [SpriteWithAttribute]?
        let mask: Byte
    }
    
    let SPRITE_NUMBER = 0x0100
    
    var registers = [Byte](repeating: 0, count: 0x08)
    var cycle: Int = 0
    var line: Int = 0
    var isValidVRAMAddr = false
    // $2005 and $2006 share one write toggle (the hardware "w" latch),
    // reset by reading $2002. false = next write is the first of the pair.
    var writeToggle = false
    var isLowerVRAMAddr: Bool {
        get { return writeToggle }
        set { writeToggle = newValue }
    }
    var isHorizontalScroll: Bool {
        get { return !writeToggle }
        set { writeToggle = !newValue }
    }
    // CHR writes invalidate cached background tile patterns.
    var chrVersion = 0
    var tilePatternCache: [Int: Sprite] = [:]
    var tilePatternCacheVersion = -1
    var spriteRAMAddr: Byte = 0
    var vRAMAddr: Word = 0x0000
    var vRAM = RAM(memory: [Byte](repeating: 0x00, count: 0x2000))
    var vRAMReadBuf: Byte = 0
    var spriteRAM = RAM(memory: [Byte](repeating: 0xFF, count: 0x0100))
    var background: [Tile] = [Tile]()
    var sprites = [SpriteWithAttribute]()
    var palette = Palette()
    var scrollX: Byte = 0
    var scrollY: Byte = 0
    
    var bus: PPU_BUS
    var interrupts: Interrupts
    var config: PPUConfig
    
    var cartridge: Cartridge?
    
    var vRAMOffset: Byte {
        get {
            return (registers[0x00][2] ? 32 : 1)
        }
    }
    
    // Effective nametable selection for rendering. On hardware this
    // lives in the loopy t/v registers: $2000 writes set the nametable
    // bits in t, but $2006 writes also overwrite them (the high byte
    // carries the nametable bits), and the second $2006 write copies
    // t to v. Games rely on this: SMB's UpdateScreen writes ctrl with
    // the playfield nametable selected, then resets the VRAM address
    // to $0000, which puts the nametable selection back to 0 for the
    // status bar / sprite-0 hit. Deriving this from $2000 alone made
    // the status bar come from the wrong nametable and sprite 0 never
    // hit, freezing the game in its hit-wait loop.
    var nameTableId: Byte = 0
    
    var isSpriteBig: Bool {
        get {
            return registers[0x00][5]
        }
        set {
            registers[0x00][5] = newValue
        }
    }
    
    
    var hasVBlankIRQEnabled: Bool {
        get {
            return registers[0][7]
        }
    }
    
    var isBackgroundEnable: Bool {
        get {
            return registers[0x01][3]
        }
    }
    
    var isSpriteEnable: Bool {
        get {
            return registers[0x01][4]
        }
    }
    
    // Coarse scroll in tiles, including the nametable bits from $2000.
    // Int math: Byte arithmetic here used to overflow/trap for large
    // scroll values combined with the nametable bits.
    var scrollTileX: Int {
        get {
            return (Int(scrollX) + ((nameTableId & 0x01) != 0 ? 256 : 0)) / 8
        }
    }

    var scrollTileY: Int {
        get {
            return (Int(scrollY) + ((nameTableId & 0x02) != 0 ? 240 : 0)) / 8
        }
    }
    
    var backgroundTableOffset: Word {
        get {
            return registers[0][4] ? 0x1000 : 0x0000
        }
    }
    
    var spriteTableOffset: Word {
        get {
            return registers[0][3] ? 0x1000 : 0x0000
        }
    }
    
    init(bus: PPU_BUS, interrupts: Interrupts, config: PPUConfig) {
        self.bus = bus
        self.interrupts = interrupts
        self.config = config
        
        for _ in 0..<SPRITE_NUMBER / 4 {
            let sprite = [Byte](repeating: 0x00, count: 128)
            let spriteWithAttribute = SpriteWithAttribute(sprite: sprite, x: 0xFF, y: 0xFF, attr: 0xFF, spriteID: 0xFF)
            sprites.append(spriteWithAttribute)
        }

        super.init()

        // Prepare the first frame's row 0 / sprites; later frames are
        // prepared when the scanline counter wraps in run().
        buildSprites()
        buildBackground(row: 0)
    }
    
    func getPalette() -> Palette.PaletteRAM {
        return palette.read()
    }
    
    func clearSpriteHit() {
        registers[0x02][6] = false
    }
    
    func setSpriteHit() {
        registers[0x02][6] = true
    }
    
    var showBackgroundLeft: Bool {
        get { return registers[0x01][1] }
    }

    var showSpritesLeft: Bool {
        get { return registers[0x01][2] }
    }

    // Is the background pixel at screen (x, y) opaque, given the current
    // scroll / nametable selection?
    func backgroundPixelOpaque(x: Int, y: Int) -> Bool {
        let bgX = x + Int(scrollX) + ((nameTableId & 0x01) != 0 ? 256 : 0)
        let bgY = y + Int(scrollY) + ((nameTableId & 0x02) != 0 ? 240 : 0)
        let tileX = (bgX / 8) % 32
        let tileY = (bgY / 8) % 30
        let tableId = ((bgY / 240) % 2) * 2 + ((bgX / 256) % 2)
        let spriteId = getSpriteId(tileX: Byte(tileX), tileY: Byte(tileY),
                                   offset: Word(tableId) * 0x400)
        let addr = backgroundTableOffset + Word(spriteId) * 16 + Word(bgY % 8)
        let bit = 7 - (bgX % 8)
        let lo = readCharacterRAM(addr)
        let hi = readCharacterRAM(addr + 8)
        return ((lo >> bit) & 0x01) != 0 || ((hi >> bit) & 0x01) != 0
    }

    // Sprite 0 hit for one scanline: an opaque sprite-0 pixel overlapping
    // an opaque background pixel. The previous implementation set the flag
    // purely from the sprite Y coordinate (at line y+8), ignoring the
    // pattern data, X position, flipping and clipping entirely, so e.g. a
    // fully transparent sprite 0 still "hit".
    // Returns the screen X of the first overlapping pixel on this
    // scanline, or nil if there is none. The flag is raised when the
    // PPU dot counter reaches that X (see run()), not at end of line:
    // games poll $2002 in a tight loop, so end-of-line timing is up to
    // a full scanline late.
    func sprite0HitXOnScanline(_ scanline: Int) -> Int? {
        guard isBackgroundEnable && isSpriteEnable else { return nil }
        let spriteY: Byte = spriteRAM.read(0)
        let tileId: Byte = spriteRAM.read(1)
        let attr: Byte = spriteRAM.read(2)
        let spriteX: Byte = spriteRAM.read(3)
        let height = isSpriteBig ? 16 : 8
        let top = Int(spriteY) + 1    // OAM Y is the top scanline minus 1
        guard scanline >= top && scanline < top + height && scanline < 240 else { return nil }

        var row = scanline - top
        if attr[7] { row = height - 1 - row }    // vertical flip

        let patternAddr: Word
        if isSpriteBig {
            var tile = tileId & 0xFE
            var tileRow = row
            if tileRow >= 8 { tile += 1; tileRow -= 8 }
            patternAddr = Word(tileId & 0x01) * 0x1000 + Word(tile) * 16 + Word(tileRow)
        } else {
            patternAddr = spriteTableOffset + Word(tileId) * 16 + Word(row)
        }
        let lo = readCharacterRAM(patternAddr)
        let hi = readCharacterRAM(patternAddr + 8)
        if lo == 0 && hi == 0 { return nil }

        for col in 0..<8 {
            let screenX = Int(spriteX) + col
            if screenX >= 255 { continue }    // x=255 (and beyond) never hits
            if screenX < 8 && (!showBackgroundLeft || !showSpritesLeft) { continue }
            let bit = attr[6] ? col : 7 - col    // horizontal flip
            if ((lo >> bit) & 0x01) == 0 && ((hi >> bit) & 0x01) == 0 { continue }
            if backgroundPixelOpaque(x: screenX, y: scanline) {
                return screenX
            }
        }
        return nil
    }
    
    func spriteOverflowOnScanline(_ scanline: Int) -> Bool {
        let height = isSpriteBig ? 16 : 8
        var count = 0
        for i in stride(from: 0, to: SPRITE_NUMBER - 1, by: 4) {
            let y: Byte = spriteRAM.read(Word(i))
            let top = Int(y) + 1
            if scanline >= top && scanline < top + height {
                count += 1
                if count > 8 { return true }
            }
        }
        return false
    }

    func setVBlank() {
        registers[0x02][7] = true
    }
    
    func isVBlank() -> Bool {
        return registers[0x02][7]
    }
    
    func clearVBlank() {
        registers[0x02][7] = false
    }
    
    
    //
    //  step
    //
    //  Advance by the given number of PPU dots (341 dots per scanline,
    //  lines 0...261, VBlank from line 241). Returns the finished frame's
    //  rendering data when the counter wraps, otherwise nil.
    //
    //  Background tile rows are built at the *start* of each 8-line band
    //  (row 0 at the wrap, row r when line reaches r*8), using the scroll
    //  values in effect at that moment. Building a row at the end of its
    //  band, as before, meant a mid-band scroll change (the sprite-0
    //  status-bar split in Super Mario Bros.) contaminated the band that
    //  was already on screen.
    //
    //  The while loop matters for OAM DMA: a 513-cycle stall is 1539 dots,
    //  more than four scanlines. Advancing only one line per call, as
    //  before, let the CPU execute several instructions while the PPU was
    //  still catching up, so those instructions observed a PPU state
    //  several lines in the past.
    func run(_ cycle: Int) -> RenderingData? {
        var remaining = cycle
        var result: RenderingData? = nil

        while remaining > 0 {
            let step = min(remaining, 341 - self.cycle)

            // Raise sprite-0 hit when the dot counter reaches the first
            // overlapping pixel on the current scanline.
            if line < 240 && registers[0x02][6] == false,
               let hitX = sprite0HitXOnScanline(line),
               self.cycle <= hitX && hitX < self.cycle + step {
                setSpriteHit()
            }

            self.cycle += step
            remaining -= step
            if self.cycle < 341 { break }
            self.cycle -= 341
            line += 1

            if line == 241 {
                setVBlank()
                if hasVBlankIRQEnabled {
                    interrupts.assertNMI()
                }
            }

            // Sprite overflow: more than 8 sprites on a scanline.
            // (Approximate timing: evaluated at the start of the line;
            // the hardware evaluates during the previous line, including
            // its well-known buggy OAM scan, which is not modeled.)
            if line <= 240 && (isBackgroundEnable || isSpriteEnable)
                && spriteOverflowOnScanline(line) {
                registers[0x02][5] = true
            }

            // Pre-render line: VBlank, sprite-0 hit and overflow flags
            // clear here.
            if line == 261 {
                clearVBlank()
                clearSpriteHit()
                registers[0x02][5] = false
            }

            if line >= 262 {
                line = 0
                let renderingData = RenderingData(palette: getPalette(),
                                                  background: isBackgroundEnable ? background : nil,
                                                  sprites: isSpriteEnable ? sprites : nil,
                                                  mask: registers[0x01])
                // Prepare the next frame once, here at the wrap. Doing this
                // on every call while line == 0 (as before) rebuilt all 64
                // sprites dozens of times per frame.
                background.removeAll()
                tilePatternCache.removeAll()
                buildSprites()
                buildBackground(row: 0)
                result = renderingData
                continue
            }

            if line <= 240 && line % 8 == 0 {
                buildBackground(row: line / 8)
            }
        }

        return result
    }
}
