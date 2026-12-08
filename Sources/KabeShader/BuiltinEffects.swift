// Original single-pass approximations, licensed under the project's MIT license.
// Each body operates on straight RGBA, normalized UVs, and source texel size.
enum BuiltinEffect {
    static let extraDeclarations: [String: String] = [
        "waterwaves": """
        uniform sampler2D g_Texture1; // {"material":"mask","mode":"opacitymask","default":"util/white"}
        uniform float g_Scale; // {"material":"scale","default":40.0}
        uniform float g_Direction; // {"material":"direction","default":0.0}
        uniform float g_Perspective; // {"material":"perspective","default":0.0}
        """,
        "waterripple": """
        uniform sampler2D g_Texture1; // {"material":"mask","mode":"opacitymask","default":"util/white"}
        """,
        "shake": """
        uniform sampler2D g_Texture1; // {"material":"flow","mode":"flowmask","default":"util/noflow"}
        uniform sampler2D g_Texture3; // {"material":"mask","mode":"opacitymask","default":"util/white"}
        """,
        "foliage": """
        uniform sampler2D g_Texture1; // {"material":"mask","mode":"opacitymask","default":"util/white"}
        """,
    ]

    static let defaultTextures: [String: String] = [
        "waterwaves": #"[null,"util/white"]"#,
        "waterripple": #"[null,"util/white"]"#,
        "shake": #"[null,"util/noflow","util/white","util/white"]"#,
        "foliage": #"[null,"util/white"]"#,
    ]

    static let bodies = [
        "waterwaves": """
        vec2 maskUV=uv*(g_Texture1Resolution.zw/max(g_Texture1Resolution.xy,vec2(1.0)));
        float mask=texSample2D(g_Texture1,maskUV).r;
        vec2 dir=rotateVec2(vec2(0.0,-1.0),g_Direction);
        float pos=abs(dot(p,dir));
        float dist=t+dot(uv,dir)*(g_Scale+g_Perspective*pos);
        vec2 offset=vec2(dir.y,-dir.x);
        float amp=s*s+g_Perspective*pos;
        c=tap(uv+sin(dist)*offset*amp*mask);
        """,
        "waterripple": """
        vec2 maskUV=uv*(g_Texture1Resolution.zw/max(g_Texture1Resolution.xy,vec2(1.0)));
        float mask=texSample2D(g_Texture1,maskUV).r;
        float r=length(p); vec2 dir=p/max(r,0.001);
        c=tap(uv+dir*sin(r*83.0-t*4.0)*exp(-r*3.0)*s*0.018*mask);
        """,
        "shake": """
        vec2 flowUV=uv*(g_Texture1Resolution.zw/max(g_Texture1Resolution.xy,vec2(1.0)));
        vec2 flow=(texSample2D(g_Texture1,flowUV).rg-vec2(0.498,0.498))*2.0;
        vec2 maskUV=uv*(g_Texture3Resolution.zw/max(g_Texture3Resolution.xy,vec2(1.0)));
        float mask=texSample2D(g_Texture3,maskUV).r;
        vec2 delta=sin(t)*s*s*flow*mask;
        c=tap(uv+delta);
        """,
        "foliage": """
        vec2 maskUV=uv*(g_Texture1Resolution.zw/max(g_Texture1Resolution.xy,vec2(1.0)));
        float mask=texSample2D(g_Texture1,maskUV).r;
        float stem=1.0-uv.y;
        c=tap(uv+vec2(stem*stem*s*(sin(3.0*t+uv.y*5.0)*0.022+cos(5.0*t+uv.x*11.0)*0.006)*mask,0.0));
        """,
        "blur": """
        vec2 d=px*max(1.0,s*8.0);
        vec4 sum=4.0*c;
        sum+=2.0*(tap(uv+vec2(d.x,0))+tap(uv-vec2(d.x,0))+tap(uv+vec2(0,d.y))+tap(uv-vec2(0,d.y)));
        sum+=tap(uv+d)+tap(uv-d)+tap(uv+vec2(d.x,-d.y))+tap(uv+vec2(-d.x,d.y));
        c=lerp(c,sum/16.0,saturate(s*4.0));
        """,
        "motionblur": """
        vec2 delta=(g_PointerPosition-g_PointerPositionLast)*s+vec2(s*10.0*px.x,0);
        vec4 sum=vec4(0);
        for(int i=0;i<9;++i) sum+=tap(uv+delta*(float(i)/8.0-0.5));
        c=sum/9.0;
        """,
        "bloom": """
        vec3 glow=vec3(0);
        for(int i=0;i<8;++i) {
            vec2 d=rotate2D(vec2(1,0),float(i)*0.785398);
            glow+=max(tap(uv+d*px*5.0).rgb-0.55,vec3(0))+max(tap(uv+d*px*12.0).rgb-0.75,vec3(0));
        }
        c.rgb+=glow*(s/8.0);
        """,
        "godrays": """
        vec2 ray=g_PointerPosition-uv; float light=0.0;
        for(int i=1;i<=16;++i) {
            float f=float(i)/17.0;
            light+=max(GetLuminance(tap(uv+ray*f*0.65).rgb)-0.55,0.0)*(1.0-f);
        }
        c.rgb+=g_Color*light*s*0.18;
        """,
        "scroll": "c=tap(frac(uv+vec2(t*s*0.1,0)));",
        "tint": "c.rgb*=lerp(vec3(1),g_Color,s);",
        "opacity": "c.a*=saturate(s);",
        "pulse": "c.rgb*=1.0+s*0.5*sin(t*3.0);",
        "blend": "vec4 top=texSample2D(g_Texture1,uv); c.rgb=lerp(c.rgb,top.rgb,s*top.a);",
        "transform": "c=tap(rotate2D(p,-s*0.3)/max(0.05,1.0+s*0.5)+0.5);",
        "perspective": """
        float z=max(0.2,1.0+p.y*s);
        c=tap(vec2(p.x/z,p.y/z)+0.5);
        """,
        "vortex": "float r=length(p); c=tap(rotate2D(p,s*exp(-r*6.0)*sin(t)*6.0)+0.5);",
        "refraction": "vec2 n=texSample2D(g_Texture1,uv).rg*2.0-1.0; c=tap(uv+n*s*0.025);",
        "fire": """
        float f=kNoise(vec2(uv.x*11.0,uv.y*4.0+t*2.0))+0.5*kNoise(uv*19.0+vec2(0,t*3.3));
        float heat=saturate((uv.y-0.72)*3.0+f*0.65-0.4);
        c.rgb+=s*vec3(1.8*heat,1.1*heat*heat,0.45*heat*heat*heat);
        """,
        "filmgrain": "c.rgb+=(kHash(floor(gl_FragCoord.xy)+floor(t*24.0))-0.5)*s*0.15;",
        "chromaticaberration": "vec2 d=p*px*16.0*s; c.r=tap(uv+d).r; c.b=tap(uv-d).b;",
        "lightshafts": """
        vec2 axis=vec2(0.08,-0.15); float beam=0.0;
        for(int i=1;i<=12;++i) {
            float f=float(i)/12.0;
            beam+=smoothstep(0.55,0.95,GetLuminance(tap(uv+axis*f).rgb))*(1.0-f);
        }
        c.rgb=BlendScreen(c.rgb,g_Color*beam*s/8.0);
        """,
        "colorize": "c.rgb=lerp(c.rgb,GetLuminance(c.rgb)*g_Color,s);",
        "reflection": """
        if(uv.y>0.5) {
            vec2 q=vec2(uv.x+sin(uv.y*90.0-t*2.0)*0.003*s,1.0-uv.y);
            c=lerp(c,tap(q)*(1.0-0.6*(uv.y-0.5)),s);
        }
        """,
        "iris": "float radius=0.72*(1.0-s); c.a*=1.0-smoothstep(radius,radius+max(px.y,0.002),length(p));",
        "localcontrast": """
        vec2 d=px*4.0;
        vec3 avg=(tap(uv+d).rgb+tap(uv-d).rgb+tap(uv+vec2(d.x,-d.y)).rgb+tap(uv+vec2(-d.x,d.y)).rgb)*0.25;
        c.rgb=max(c.rgb+(c.rgb-avg)*s*2.0,vec3(0));
        """,
        "skew": "c=tap(uv+vec2(p.y*s*0.4,0));",
        "fisheye": "float r2=dot(p,p); c=tap(0.5+p*(1.0+s*(r2-0.25)));",
        "swing": "vec2 pivot=vec2(0.5,0.0); c=tap(pivot+rotate2D(uv-pivot,sin(t*1.6)*s*0.22));",
        "twirl": "float f=max(0.0,1.0-2.0*length(p)); c=tap(0.5+rotate2D(p,s*f*f*6.283185));",
        "spin": "c=tap(0.5+rotate2D(p,-t*s));",
        "clouds": """
        vec2 q=uv*5.0+vec2(t*0.12,0);
        float cloud=0.56*kNoise(q)+0.28*kNoise(q*2.1)+0.16*kNoise(q*4.3);
        c.rgb=lerp(c.rgb,g_Color,s*smoothstep(0.38,0.76,cloud));
        """,
        "depthparallax": "float depth=texSample2D(g_Texture1,uv).r; c=tap(uv+(g_PointerPosition-0.5)*(depth-0.5)*s*0.12);",
        "cursorripple": """
        vec2 d=uv-g_PointerPosition; float r=length(d);
        float ring=exp(-12.0*r)*sin(r*110.0-t*6.0);
        c=tap(uv+d/max(r,0.001)*s*ring*0.02);
        """,
        "xray": "float l=1.0-GetLuminance(c.rgb); c.rgb=lerp(c.rgb,vec3(0.55*l,l,l),s);",
        "edgeglow": """
        float dx=GetLuminance(tap(uv+vec2(px.x,0)).rgb-tap(uv-vec2(px.x,0)).rgb);
        float dy=GetLuminance(tap(uv+vec2(0,px.y)).rgb-tap(uv-vec2(0,px.y)).rgb);
        c.rgb+=g_Color*length(vec2(dx,dy))*s*3.0;
        """,
        "nitro": """
        vec3 streak=vec3(0);
        for(int i=1;i<=8;++i) streak+=tap(uv-p*float(i)*0.015*s).rgb;
        c.rgb=lerp(c.rgb,streak*0.125,s)+g_Color*s*pow(length(p),3.0)*0.6;
        """,
        "pulse_audio": """
        float bass=(g_AudioSpectrum16Left[0]+g_AudioSpectrum16Right[0]+g_AudioSpectrum16Left[1]+g_AudioSpectrum16Right[1])*0.25;
        c=tap(0.5+p/(1.0+s*bass*0.08)); c.rgb*=1.0+s*bass*0.5;
        """,
    ]
}
