import SwiftUI

extension View {
    func restoreSurface(radius:CGFloat = 18) -> some View {
        let shape = RoundedRectangle(cornerRadius:radius,style:.continuous)
        return background(Palette.card,in:shape)
            .overlay(shape.strokeBorder(Palette.border.opacity(0.19),lineWidth:1))
    }
}

extension WorkspaceTab {
    var tint:Color {
        switch self {
        case .overview,.documents: return .blue
        case .catalog,.installed: return .indigo
        case .diagnostics,.photos: return .pink
        case .profiles,.queue: return .purple
        case .battery,.backups: return .green
        case .home,.archive: return .orange
        case .tools: return .secondary
        }
    }
}

struct WorkspaceGlyph:View {
    let symbol:String
    let tint:Color
    let size:CGFloat
    init(tab:WorkspaceTab,size:CGFloat = 23) {
        self.init(symbol:tab.symbol,tint:tab.tint,size:size)
    }
    init(symbol:String,tint:Color,size:CGFloat = 23) {
        self.symbol=symbol
        self.tint=tint
        self.size=size
    }
    var body:some View {
        Image(systemName:symbol)
            .symbolRenderingMode(.monochrome)
            .font(.system(size:size*0.55,weight:.semibold))
            .foregroundStyle(Color.white)
            .frame(width:size,height:size)
            .background(LinearGradient(colors:[tint.opacity(0.85),tint],
                                       startPoint:.topLeading,endPoint:.bottomTrailing),
                        in:RoundedRectangle(cornerRadius:size*0.28,style:.continuous))
            .accessibilityHidden(true)
    }
}

struct SidebarUtilityLabel:View {
    let title:String
    let symbol:String
    let tint:Color
    var body:some View {
        HStack(spacing:9) {
            WorkspaceGlyph(symbol:symbol,tint:tint)
            Text(L(title)).font(.system(size:13)).lineLimit(1).minimumScaleFactor(0.84)
        }.padding(.vertical,2).frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
    }
}

// A fixed-size drawing. No animation clock or decoded wallpaper in memory.
struct DeviceIllustration:View {
    let tablet:Bool
    private var width:CGFloat {tablet ? 135:89}
    private var height:CGFloat {tablet ? 169:182}
    var body:some View {
        let shell = RoundedRectangle(cornerRadius:tablet ? 13:21,style:.continuous)
        ZStack(alignment:.top) {
            shell.fill(.black)
            ZStack {
                LinearGradient(colors:[Color(red:0.34,green:0.19,blue:0.91),.indigo,.blue,.cyan],
                               startPoint:.top,endPoint:.bottomTrailing)
                ForEach(0..<4) { n in
                    Ellipse().fill(LinearGradient(colors:[.white.opacity(0.99),.cyan,.blue,.indigo,.purple],
                                                 startPoint:.topLeading,endPoint:.bottomTrailing))
                        .overlay(Ellipse().stroke(.white.opacity(0.42),lineWidth:0.9))
                        .frame(width:210,height:140)
                        .rotationEffect(.degrees(Double(-48+n*18)))
                        .offset(x:CGFloat(48-n*23),y:CGFloat(5+n*26))
                }
            }.frame(width:width-9,height:height-9)
             .clipShape(RoundedRectangle(cornerRadius:tablet ? 10:17,style:.continuous))
             .padding(.top,4.5)
            if !tablet { Capsule().fill(.black).frame(width:26,height:7).padding(.top,8) }
        }.frame(width:width,height:height)
         .overlay(shell.stroke(LinearGradient(colors:[.white,.gray,.white,.gray],startPoint:.topLeading,endPoint:.bottomTrailing),lineWidth:2))
         .rotationEffect(.degrees(11))
         .shadow(color:.black.opacity(0.32),radius:12,x:1,y:11)
         .accessibilityHidden(true)
    }
}

struct DeviceBackdrop:View {
    var body:some View {
        GeometryReader { proxy in
            ZStack {
                LinearGradient(colors:[Color(red:0.055,green:0.106,blue:0.23),
                                       Color(red:0.12,green:0.20,blue:0.45),
                                       Color(red:0.27,green:0.23,blue:0.72)],
                               startPoint:.leading,endPoint:.trailing)
                RadialGradient(colors:[.cyan.opacity(0.65),.blue.opacity(0.21),.clear],
                               center:UnitPoint(x:0.74,y:1.28),startRadius:0,endRadius:340)
                ForEach(0..<4) { n in
                    Circle().strokeBorder(.white.opacity(0.12),lineWidth:1)
                        .frame(width:CGFloat(236+n*72),height:CGFloat(236+n*72))
                        .position(x:proxy.size.width-137,y:proxy.size.height*0.6)
                }
            }
        }.accessibilityHidden(true)
    }
}
