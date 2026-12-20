//
//  PPU+IO.swift
//  StNesEmu
//
//  Created by paraches on 2018/11/23.
//  Copyright © 2018年 paraches lifestyle lab. All rights reserved.
//

import Foundation


extension Address {
    static let ppuCtrl: Address = 0x2000
    static let ppucMask: Address = 0x2001
    static let ppuStatus: Address = 0x2002
    static let oamAddress: Address = 0x2003
    static let oamData: Address = 0x2004
    static let ppuScroll: Address = 0x2005
    static let ppuAddress: Address = 0x2006
    static let ppuData: Address = 0x2007
    static let oamDMA: Address = 0x4014
}

extension PPU {
    //
    //  Character RAM
    //
    func readCharacterRAM(_ addr: Word) -> Byte {
        return bus.read(addr)
    }
    
    func writeCharacterRAM(_ addr: Word, _ data: Byte) {
        bus.write(addr, data)
        chrVersion += 1
    }

    //
    //  VRAM
    //
    func readVRam() -> Byte {
        let buf = vRAMReadBuf
        if vRAMAddr >= 0x3F00 {
            // Palette reads return immediately (no buffer delay); the
            // buffer is filled with the nametable byte "underneath".
            let paletteIndex = palette.getPaletteAddr(Byte(vRAMAddr & 0xFF))
            let value = palette.read()[Int(paletteIndex)]
            vRAMReadBuf = vRAM.read(mirrorDownSpriteAddr(0x0F00 + (vRAMAddr & 0xFF)))
            vRAMAddr += Word(vRAMOffset)
            return value
        }
        if vRAMAddr >= 0x2000 {
            vRAMReadBuf = vRAM.read(calcVRAMAddr())
        } else {
            vRAMReadBuf = readCharacterRAM(vRAMAddr)
        }
        vRAMAddr += Word(vRAMOffset)
        return buf
    }

    //
    //
    //
    func read(_ addr: Word) -> Byte {
        switch 0x2000 + addr {
        case .ppuStatus:
            writeToggle = false
            let data = registers[Int(addr)]
            clearVBlank()
            return data
        case .oamData:
            return spriteRAM.read(Word(spriteRAMAddr))
        case .ppuData:
            return readVRam()
        default:
            return 0
        }
    }
    
    func write(_ addr: Word, _ data: Byte) {
        switch 0x2000 + addr {
        case .ppuCtrl:
            let wasEnabled = registers[Int(addr)][7]
            registers[Int(addr)] = data
            nameTableId = data & 0x03
            // Enabling NMI (0->1) while the VBlank flag is already set
            // asserts NMI immediately on hardware. Rewriting the same
            // enabled value must not retrigger it.
            if !wasEnabled && data[7] && isVBlank() {
                interrupts.assertNMI()
            } else if !data[7] {
                interrupts.deassertNMI()
            }
        case .oamAddress:
            writeSpriteRAMAddr(data)
        case .oamData:
            writeSpriteRAMData(data)
        case .ppuScroll:
            writeScrollData(data)
        case .ppuAddress:
            writeVRAMAddr(data)
        case .ppuData:
            writeVRAMData(data)
        default:
            registers[Int(addr)] = data
        }
    }

    //
    //  Sprite RAM  (OAM)
    //
    func writeSpriteRAMAddr(_ data: Byte) {
        spriteRAMAddr = data
    }
    
    func writeSpriteRAMData(_ data: Byte) {
        spriteRAM.write(Word(spriteRAMAddr), data)
        spriteRAMAddr = spriteRAMAddr &+ 1
    }

    //
    //  Scroll data
    //
    func writeScrollData(_ data: Byte) {
        if !writeToggle {
            scrollX = data
        } else {
            scrollY = data
        }
        writeToggle = !writeToggle
    }

    //
    //  VRAM
    //
    func writeVRAMAddr(_ data: Byte) {
        if !writeToggle {
            vRAMAddr = (Word(data & 0x3F) << 8) | (vRAMAddr & 0x00FF)
            isValidVRAMAddr = false
        } else {
            vRAMAddr = (vRAMAddr & 0xFF00) | Word(data)
            isValidVRAMAddr = true
            // Second $2006 write copies t to v: the address bits become
            // the rendering nametable / coarse scroll selection.
            nameTableId = Byte((vRAMAddr >> 10) & 0x03)
            scrollX = Byte((vRAMAddr & 0x1F) * 8)
            scrollY = Byte(((vRAMAddr >> 5) & 0x1F) * 8 + ((vRAMAddr >> 12) & 0x07))
        }
        writeToggle = !writeToggle
    }
    
    // Nametable offset into VRAM, with mirroring applied. Writes used to
    // skip mirroring while reads applied it, so the two disagreed.
    func calcVRAMAddr() -> Word {
        let offset: Word
        if vRAMAddr >= 0x3000 && vRAMAddr < 0x3F00 {
            offset = vRAMAddr - 0x3000    // $3000-$3EFF mirrors $2000-$2EFF
        } else {
            offset = vRAMAddr - 0x2000
        }
        return mirrorDownSpriteAddr(offset)
    }

    func writeVRAMData(_ data: Byte) {
        if vRAMAddr >= 0x2000 {
            if vRAMAddr >= 0x3F00 && vRAMAddr < 0x4000 {
                palette.write(vRAMAddr - 0x3F00, data)
            }
            else {
                writeVRAM(calcVRAMAddr(), data)
            }
        }
        else {
            writeCharacterRAM(vRAMAddr, data)
        }
        vRAMAddr += Word(vRAMOffset)
    }
    
    func writeVRAM(_ addr: Word, _ data: Byte) {
        vRAM.write(addr, data)
    }

    //
    //  OAM DMA
    //
    func transferSprite(_ index: Byte, _ data: Byte) {
        let addr = Word(index) + Word(spriteRAMAddr)
        spriteRAM.write(addr % 0x0100, data)
    }

}
