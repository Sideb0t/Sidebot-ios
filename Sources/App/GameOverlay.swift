import Foundation

/// The on-screen gamepad that sits over a web game, and the switches around it.
///
/// The overlay is plain DOM injected into the page: each control dispatches the keyboard or mouse events a desktop
/// game already listens for, so it works without the site cooperating. Four layouts cover a console pad, an Xbox pad,
/// a phone shooter and a compact keyboard. Nothing here is visible outside the game browser.
enum GamepadLayout: String, CaseIterable, Identifiable {
    case off
    case ps5
    case xbox
    case mobile
    case keyboard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return L10n.t("Вимкнено", "Off", ru: "Выключено", de: "Aus")
        case .ps5: return "PS5"
        case .xbox: return "Xbox"
        case .mobile: return L10n.t("Телефон", "Phone", ru: "Телефон", de: "Telefon")
        case .keyboard: return L10n.t("Клавіатура", "Keyboard", ru: "Клавиатура", de: "Tastatur")
        }
    }
}

enum GameOverlay {
    static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

    /// Removes a previous overlay, so switching layouts never stacks two of them.
    static let removeJS = "try{var o=document.getElementById('sb-pad');if(o)o.remove();}catch(e){}"

    static func javascript(layout: GamepadLayout) -> String {
        guard layout != .off else { return removeJS }
        return removeJS + "\n" + body(layout: layout)
    }

    /// Types a cheat code into the focused page: one keydown/keyup pair per character.
    static func cheatJS(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
        return """
        (function(){
          var s='\(escaped)';
          var i=0;
          function key(c){
            var code = c.toUpperCase().charCodeAt(0);
            ['keydown','keyup'].forEach(function(type){
              var e = new KeyboardEvent(type, {key:c, code:'Key'+c.toUpperCase(), keyCode:code, which:code, bubbles:true});
              (document.activeElement||document.body).dispatchEvent(e);
              window.dispatchEvent(e);
            });
          }
          var t=setInterval(function(){ if(i>=s.length){clearInterval(t);return;} key(s.charAt(i)); i++; }, 45);
        })();
        """
    }

    private static func body(layout: GamepadLayout) -> String {
        let spec = controlSpec(layout)
        return """
        (function(){
          var spec = \(spec);
          var root = document.createElement('div');
          root.id = 'sb-pad';
          root.style.cssText = 'position:fixed;inset:0;z-index:2147483647;pointer-events:none;font-family:-apple-system,sans-serif;';
          var style = document.createElement('style');
          style.textContent = '#sb-pad .sb-c{position:absolute;pointer-events:auto;display:flex;align-items:center;justify-content:center;color:#fff;background:rgba(20,22,30,.42);border:1px solid rgba(255,255,255,.25);border-radius:999px;font-size:11px;font-weight:700;user-select:none;-webkit-user-select:none;backdrop-filter:blur(2px);}' +
            '#sb-pad .sb-c.on{background:rgba(90,200,255,.55);}' +
            '#sb-pad .sb-stick{position:absolute;pointer-events:auto;border-radius:999px;border:1px solid rgba(255,255,255,.3);background:rgba(20,22,30,.32);}' +
            '#sb-pad .sb-knob{position:absolute;width:44px;height:44px;margin:-22px 0 0 -22px;border-radius:999px;background:rgba(255,255,255,.55);}';
          document.head.appendChild(style);
          document.body.appendChild(root);

          function press(key, code, down){
            var e = new KeyboardEvent(down?'keydown':'keyup', {key:key, code:code, bubbles:true});
            (document.activeElement||document.body).dispatchEvent(e);
            window.dispatchEvent(e);
          }
          function mouse(type, x, y, button){
            var e = new MouseEvent(type, {clientX:x, clientY:y, button:button||0, buttons:type==='mouseup'?0:1, bubbles:true});
            var target = document.elementFromPoint(x,y) || document.body;
            target.dispatchEvent(e);
          }

          spec.buttons.forEach(function(b){
            var el = document.createElement('div');
            el.className='sb-c';
            el.textContent=b.label;
            el.style.cssText += 'left:'+b.x+'%;top:'+b.y+'%;width:'+(b.w||54)+'px;height:'+(b.h||54)+'px;';
            el.addEventListener('pointerdown', function(ev){ ev.preventDefault(); el.classList.add('on');
              if(b.key) press(b.key,b.code||('Key'+b.key.toUpperCase()),true);
              if(b.mouse) mouse('mousedown', window.innerWidth*0.7, window.innerHeight*0.5, 0);
            });
            var up = function(ev){ el.classList.remove('on');
              if(b.key) press(b.key,b.code||('Key'+b.key.toUpperCase()),false);
              if(b.mouse) mouse('mouseup', window.innerWidth*0.7, window.innerHeight*0.5, 0);
            };
            el.addEventListener('pointerup', up);
            el.addEventListener('pointercancel', up);
            el.addEventListener('pointerleave', up);
            root.appendChild(el);
          });

          (spec.sticks||[]).forEach(function(s){
            var base = document.createElement('div'); base.className='sb-stick';
            base.style.cssText += 'left:'+s.x+'%;top:'+s.y+'%;width:118px;height:118px;margin:-59px 0 0 -59px;';
            var knob = document.createElement('div'); knob.className='sb-knob';
            knob.style.left='59px'; knob.style.top='59px';
            base.appendChild(knob); root.appendChild(base);
            var active=false, cx=0, cy=0;
            base.addEventListener('pointerdown', function(ev){ active=true; cx=ev.clientX; cy=ev.clientY; base.setPointerCapture(ev.pointerId); ev.preventDefault(); });
            base.addEventListener('pointermove', function(ev){
              if(!active) return;
              var dx = Math.max(-50, Math.min(50, ev.clientX-cx));
              var dy = Math.max(-50, Math.min(50, ev.clientY-cy));
              knob.style.transform='translate('+dx+'px,'+dy+'px)';
              var nx = dx/50, ny = dy/50;
              var map = s.map;
              Object.keys(map).forEach(function(axis){
                var value = axis==='x'? nx : ny;
                map[axis].forEach(function(k){
                  var on = (value>0.35 && k.dir>0) || (value<-0.35 && k.dir<0);
                  if(on && !k.state){ k.state=true; press(k.key,k.code,true); }
                  if(!on && k.state){ k.state=false; press(k.key,k.code,false); }
                });
              });
            });
            var end=function(){ active=false; knob.style.transform='translate(0,0)';
              Object.keys(s.map).forEach(function(a){ s.map[a].forEach(function(k){ if(k.state){k.state=false; press(k.key,k.code,false);} }); }); };
            base.addEventListener('pointerup', end);
            base.addEventListener('pointercancel', end);
          });

          // Mouse look area for the phone layout: drags move the pointer like a mouse would.
          if(spec.look){
            var look=document.createElement('div');
            look.style.cssText='position:absolute;left:52%;top:18%;width:46%;height:58%;pointer-events:auto;';
            var last=null;
            look.addEventListener('pointerdown', function(ev){ last={x:ev.clientX,y:ev.clientY}; look.setPointerCapture(ev.pointerId); });
            look.addEventListener('pointermove', function(ev){ if(!last) return;
              var dx=ev.clientX-last.x, dy=ev.clientY-last.y; last={x:ev.clientX,y:ev.clientY};
              var e=new MouseEvent('mousemove',{movementX:dx, movementY:dy, clientX:ev.clientX, clientY:ev.clientY, bubbles:true});
              (document.elementFromPoint(ev.clientX,ev.clientY)||document.body).dispatchEvent(e); });
            look.addEventListener('pointerup', function(){ last=null; });
            root.appendChild(look);
          }
        })();
        """
    }

    private static func controlSpec(_ layout: GamepadLayout) -> String {
        switch layout {
        case .off:
            return "{}"
        case .ps5:
            return """
            {buttons:[
              {label:'△',key:'i',x:88,y:26},{label:'○',key:'l',x:93,y:34},{label:'×',key:'k',x:88,y:42},{label:'□',key:'j',x:83,y:34},
              {label:'L1',key:'q',x:6,y:30},{label:'L2',key:'1',x:6,y:20},
              {label:'R1',key:'e',x:83,y:18},{label:'R2',key:'3',x:88,y:10},
              {label:'Options',key:'Enter',code:'Enter',x:47,y:20,w:76,h:32},
              {label:'D↑',key:'ArrowUp',code:'ArrowUp',x:17,y:46,w:34,h:34},
              {label:'D↓',key:'ArrowDown',code:'ArrowDown',x:17,y:64,w:34,h:34},
              {label:'D←',key:'ArrowLeft',code:'ArrowLeft',x:11,y:55,w:34,h:34},
              {label:'D→',key:'ArrowRight',code:'ArrowRight',x:23,y:55,w:34,h:34}
            ],sticks:[
              {x:16,y:78,map:{x:[{key:'a',code:'KeyA',dir:-1},{key:'d',code:'KeyD',dir:1}],y:[{key:'w',code:'KeyW',dir:-1},{key:'s',code:'KeyS',dir:1}]}},
              {x:84,y:78,map:{x:[{key:'ArrowLeft',code:'ArrowLeft',dir:-1},{key:'ArrowRight',code:'ArrowRight',dir:1}],y:[{key:'ArrowUp',code:'ArrowUp',dir:-1},{key:'ArrowDown',code:'ArrowDown',dir:1}]}}
            ]}
            """
        case .xbox:
            return """
            {buttons:[
              {label:'Y',key:'i',x:88,y:26},{label:'B',key:'l',x:93,y:34},{label:'A',key:'k',x:88,y:42},{label:'X',key:'j',x:83,y:34},
              {label:'LB',key:'q',x:6,y:30},{label:'LT',key:'1',x:6,y:20},
              {label:'RB',key:'e',x:83,y:18},{label:'RT',key:'3',x:88,y:10},
              {label:'Menu',key:'Enter',code:'Enter',x:47,y:20,w:76,h:32},
              {label:'D↑',key:'ArrowUp',code:'ArrowUp',x:17,y:46,w:34,h:34},
              {label:'D↓',key:'ArrowDown',code:'ArrowDown',x:17,y:64,w:34,h:34},
              {label:'D←',key:'ArrowLeft',code:'ArrowLeft',x:11,y:55,w:34,h:34},
              {label:'D→',key:'ArrowRight',code:'ArrowRight',x:23,y:55,w:34,h:34}
            ],sticks:[
              {x:16,y:78,map:{x:[{key:'a',code:'KeyA',dir:-1},{key:'d',code:'KeyD',dir:1}],y:[{key:'w',code:'KeyW',dir:-1},{key:'s',code:'KeyS',dir:1}]}},
              {x:84,y:78,map:{x:[{key:'ArrowLeft',code:'ArrowLeft',dir:-1},{key:'ArrowRight',code:'ArrowRight',dir:1}],y:[{key:'ArrowUp',code:'ArrowUp',dir:-1},{key:'ArrowDown',code:'ArrowDown',dir:1}]}}
            ]}
            """
        case .mobile:
            return """
            {look:true,buttons:[
              {label:'FIRE',mouse:true,x:82,y:62,w:84,h:84},
              {label:'JUMP',key:' ',code:'Space',x:72,y:44,w:66,h:66},
              {label:'E',key:'e',x:68,y:72,w:56,h:56},
              {label:'R',key:'r',x:66,y:34,w:56,h:56},
              {label:'Shift',key:'Shift',code:'ShiftLeft',x:88,y:82,w:64,h:40}
            ],sticks:[
              {x:18,y:70,map:{x:[{key:'a',code:'KeyA',dir:-1},{key:'d',code:'KeyD',dir:1}],y:[{key:'w',code:'KeyW',dir:-1},{key:'s',code:'KeyS',dir:1}]}}
            ]}
            """
        case .keyboard:
            return """
            {buttons:[
              {label:'W',key:'w',x:30,y:16,w:44,h:38},{label:'A',key:'a',x:21,y:26,w:44,h:38},{label:'S',key:'s',x:30,y:26,w:44,h:38},{label:'D',key:'d',x:39,y:26,w:44,h:38},
              {label:'↑',key:'ArrowUp',code:'ArrowUp',x:62,y:16,w:44,h:38},{label:'←',key:'ArrowLeft',code:'ArrowLeft',x:53,y:26,w:44,h:38},{label:'↓',key:'ArrowDown',code:'ArrowDown',x:62,y:26,w:44,h:38},{label:'→',key:'ArrowRight',code:'ArrowRight',x:71,y:26,w:44,h:38},
              {label:'1',key:'1',x:10,y:44,w:34,h:32},{label:'2',key:'2',x:15,y:44,w:34,h:32},{label:'3',key:'3',x:20,y:44,w:34,h:32},{label:'4',key:'4',x:25,y:44,w:34,h:32},{label:'5',key:'5',x:30,y:44,w:34,h:32},
              {label:'Q',key:'q',x:10,y:54,w:36,h:34},{label:'E',key:'e',x:16,y:54,w:36,h:34},{label:'R',key:'r',x:22,y:54,w:36,h:34},{label:'F',key:'f',x:28,y:54,w:36,h:34},
              {label:'Shift',key:'Shift',code:'ShiftLeft',x:7,y:66,w:60,h:38},{label:'Ctrl',key:'Control',code:'ControlLeft',x:15,y:66,w:54,h:38},
              {label:'Space',key:' ',code:'Space',x:36,y:66,w:130,h:38},{label:'Tab',key:'Tab',code:'Tab',x:51,y:66,w:50,h:38},
              {label:'Enter',key:'Enter',code:'Enter',x:70,y:66,w:60,h:38},{label:'Esc',key:'Escape',code:'Escape',x:85,y:66,w:46,h:38},
              {label:'ЛКМ',mouse:true,x:78,y:44,w:56,h:40},{label:'ПКМ',mouse:true,x:87,y:44,w:56,h:40}
            ],sticks:[]}
            """
        }
    }
}
