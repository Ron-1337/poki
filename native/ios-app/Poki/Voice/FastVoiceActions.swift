import Foundation
import PiSwiftAgent
import PiSwiftAI
import PokiCore

enum FastVoiceRunOutcome: Equatable, Sendable {
    /// The planner finished the request or a direct action completed.
    case completed
    /// Input was dispatched. The app’s final result has not been verified.
    case dispatched
    case needsOwnerApproval(String)
    case declined(String)
    case cancelled
    case failed(String)
}

enum FastVoiceActionEvent: Equatable, Sendable {
    /// UI phase update while preparing or running a phone input (`Working` vs `Typing`).
    case stateChanged(isTyping: Bool)
    /// Emitted only after a real phone input or verified link launch has succeeded on the device.
    /// `completedAtUptime` carries the monotonic timestamp captured immediately after input completion,
    /// excluding any post-action screen refresh or reread.
    case inputCommitted(isTyping: Bool, completedAtUptime: TimeInterval?)
}

enum FastVoiceStreamFinishReason: Equatable, Sendable {
    case normal
    case truncated
    case aborted
}

enum FastVoiceStreamEvent: Equatable, Sendable {
    case textDelta(String)
    case error(String)
    case done(FastVoiceStreamFinishReason)
}

struct FastVoiceModelSelection: Sendable {
    let provider: ModelProvider
    let model: PiSwiftAI.Model
    let thinkingLevel: PiSwiftAgent.ThinkingLevel
    let apiReasoning: PiSwiftAI.ThinkingLevel?
}

enum FastVoiceFastPath {
    enum Action: Equatable, Sendable {
        case openApp(bundleID: String)
        case openSettingsPage(page: String)
        case goHome
        case back
        case scroll(direction: String, distance: String)
    }

    private static let multiStepMarkers = [
        "然后", "接着", "并且", "再", "并", "顺便", "同时", "和",
        " and ", " then ", " after ", " also ",
        ";", "；", "、",
    ]

    private static let questionMarkers = [
        "?", "？", "吗", "多少", "什么", "哪里", "为什么", "怎么",
        "what ", "how ", "why ", "where ", "who ", "when ",
    ]

    /// Characters stripped from the edges of an utterance before matching. Question marks are
    /// intentionally excluded so questions remain rejected by `questionMarkers`.
    private static let edgePunctuation = CharacterSet(charactersIn: ".。!！,，;；:：、\"'“”‘’()（）")

    private static let politePrefixes = [
        "请帮我", "請幫我", "麻烦帮我", "麻煩幫我", "帮我", "幫我",
        "麻烦", "麻煩", "给我", "給我", "我要", "我想", "好的", "那个", "那個",
        "请", "請", "嗯", "好", "哎",
        "hey poki", "ok poki", "okay poki", "poki",
        "please", "okay", "ok", "hey",
    ]

    private static let openPrefixes = [
        "open ", "launch ", "start ",
        "打开", "打開", "启动", "啟動", "开启", "開啟", "进入", "進入",
    ]

    private static let openTargetLeadingFillers = [
        "一下", "一个", "一個", "下", "个", "個", "the ",
    ]

    private static let openTargetTrailingFillers = [
        "一下", "吧", "呀", "啊", "呢", " app", "应用", "應用", "软件", "軟體", "程序", "程式",
    ]

    /// Common-noun aliases that remain valid for exact single-clause opens ("打开文件", "open home")
    /// but are too ambiguous to match as prefixes of longer utterances ("打开文件夹里的图", "open home page").
    private static let ambiguousLeadingAppPrefixes: Set<String> = [
        "home", "red", "files", "文件", "檔案", "家庭", "商店", "健康",
    ]

    private static let leadingAppAlternativePrefixes = [
        "或者", "还是", "還是", "or ", "or,",
    ]

    private static let leadingAppConjunctionPrefixes = [
        "和", "与", "與", "跟",
    ]

    private static let leadingAppPostMatchFillers = [
        " app", "应用", "應用", "软件", "軟體", "程序", "程式", "一下", "吧",
    ]

    /// Spoken Chinese/English aliases for high-frequency apps used only by Fast Voice launch
    /// matching (kept separate from `KnownApps` so chat app-capsule scanning stays unaffected).
    private static let spokenAppAliases: [String: String] = [
        // Apple system apps
        "计算器": "com.apple.calculator", "计算机": "com.apple.calculator", "計算機": "com.apple.calculator",
        "calculator": "com.apple.calculator", "calc": "com.apple.calculator",
        "设置": "com.apple.Preferences", "系统设置": "com.apple.Preferences", "設定": "com.apple.Preferences",
        "系統設定": "com.apple.Preferences", "系统设定": "com.apple.Preferences",
        "settings": "com.apple.Preferences", "system settings": "com.apple.Preferences",
        "相册": "com.apple.mobileslideshow", "相冊": "com.apple.mobileslideshow", "照片": "com.apple.mobileslideshow",
        "图库": "com.apple.mobileslideshow", "圖庫": "com.apple.mobileslideshow",
        "photos": "com.apple.mobileslideshow", "gallery": "com.apple.mobileslideshow",
        "相机": "com.apple.camera", "相機": "com.apple.camera", "拍照": "com.apple.camera",
        "照相机": "com.apple.camera", "照相機": "com.apple.camera", "camera": "com.apple.camera",
        "时钟": "com.apple.mobiletimer", "時鐘": "com.apple.mobiletimer", "闹钟": "com.apple.mobiletimer",
        "鬧鐘": "com.apple.mobiletimer", "计时器": "com.apple.mobiletimer", "計時器": "com.apple.mobiletimer",
        "clock": "com.apple.mobiletimer", "alarm": "com.apple.mobiletimer", "timer": "com.apple.mobiletimer",
        "备忘录": "com.apple.mobilenotes", "備忘錄": "com.apple.mobilenotes", "记事本": "com.apple.mobilenotes",
        "記事本": "com.apple.mobilenotes", "notes": "com.apple.mobilenotes",
        "信息": "com.apple.MobileSMS", "訊息": "com.apple.MobileSMS", "短信": "com.apple.MobileSMS",
        "簡訊": "com.apple.MobileSMS", "messages": "com.apple.MobileSMS", "imessage": "com.apple.MobileSMS",
        "sms": "com.apple.MobileSMS",
        "电话": "com.apple.mobilephone", "電話": "com.apple.mobilephone", "phone": "com.apple.mobilephone",
        "地图": "com.apple.Maps", "地圖": "com.apple.Maps", "苹果地图": "com.apple.Maps",
        "蘋果地圖": "com.apple.Maps", "maps": "com.apple.Maps", "apple maps": "com.apple.Maps",
        "浏览器": "com.apple.mobilesafari", "瀏覽器": "com.apple.mobilesafari",
        "safari": "com.apple.mobilesafari", "safari浏览器": "com.apple.mobilesafari",
        "safari瀏覽器": "com.apple.mobilesafari", "safari 浏览器": "com.apple.mobilesafari",
        "天气": "com.apple.weather", "天氣": "com.apple.weather", "weather": "com.apple.weather",
        "日历": "com.apple.mobilecal", "行事曆": "com.apple.mobilecal", "calendar": "com.apple.mobilecal",
        "提醒事项": "com.apple.reminders", "提醒事項": "com.apple.reminders", "reminders": "com.apple.reminders",
        "邮件": "com.apple.mobilemail", "郵件": "com.apple.mobilemail", "邮箱": "com.apple.mobilemail",
        "郵箱": "com.apple.mobilemail", "mail": "com.apple.mobilemail", "apple mail": "com.apple.mobilemail",
        "音乐": "com.apple.Music", "音樂": "com.apple.Music", "苹果音乐": "com.apple.Music",
        "music": "com.apple.Music", "apple music": "com.apple.Music",
        "应用商店": "com.apple.AppStore", "應用商店": "com.apple.AppStore", "商店": "com.apple.AppStore",
        "app store": "com.apple.AppStore", "appstore": "com.apple.AppStore",
        "文件": "com.apple.DocumentsApp", "檔案": "com.apple.DocumentsApp", "files": "com.apple.DocumentsApp",
        "快捷指令": "com.apple.shortcuts", "捷徑": "com.apple.shortcuts", "shortcuts": "com.apple.shortcuts",
        "通讯录": "com.apple.MobileAddressBook", "聯絡人": "com.apple.MobileAddressBook",
        "联系人": "com.apple.MobileAddressBook", "contacts": "com.apple.MobileAddressBook",
        "钱包": "com.apple.Passbook", "錢包": "com.apple.Passbook", "wallet": "com.apple.Passbook",
        "健康": "com.apple.Health", "health": "com.apple.Health",
        "查找": "com.apple.findmy", "尋找": "com.apple.findmy", "find my": "com.apple.findmy", "findmy": "com.apple.findmy",
        "语音备忘录": "com.apple.VoiceMemos", "語音備忘錄": "com.apple.VoiceMemos",
        "录音": "com.apple.VoiceMemos", "錄音": "com.apple.VoiceMemos", "voice memos": "com.apple.VoiceMemos",
        "翻译": "com.apple.Translate", "翻譯": "com.apple.Translate", "translate": "com.apple.Translate",
        "播客": "com.apple.podcasts", "podcasts": "com.apple.podcasts",
        "股市": "com.apple.stocks", "股票": "com.apple.stocks", "stocks": "com.apple.stocks",
        "健身": "com.apple.Fitness", "fitness": "com.apple.Fitness",
        "家庭": "com.apple.Home", "home": "com.apple.Home",
        "无边记": "com.apple.freeform", "無邊記": "com.apple.freeform", "freeform": "com.apple.freeform",
        "facetime": "com.apple.facetime", "testflight": "com.apple.TestFlight",

        // Popular China apps
        "微信": "com.tencent.xin", "wechat": "com.tencent.xin", "weixin": "com.tencent.xin",
        "支付宝": "com.alipay.iphoneclient", "支付寶": "com.alipay.iphoneclient", "alipay": "com.alipay.iphoneclient",
        "淘宝": "com.taobao.taobao4iphone", "淘寶": "com.taobao.taobao4iphone", "taobao": "com.taobao.taobao4iphone",
        "京东": "com.360buy.jdmobile", "京東": "com.360buy.jdmobile", "jd": "com.360buy.jdmobile",
        "拼多多": "com.xunmeng.pinduoduo", "pinduoduo": "com.xunmeng.pinduoduo", "pdd": "com.xunmeng.pinduoduo",
        "美团": "com.meituan.imeituan", "美團": "com.meituan.imeituan", "meituan": "com.meituan.imeituan",
        "美团外卖": "com.meituan.itakeaway", "美團外賣": "com.meituan.itakeaway", "meituan waimai": "com.meituan.itakeaway",
        "饿了么": "me.ele.ios.eleme", "餓了麼": "me.ele.ios.eleme", "淘宝闪购": "me.ele.ios.eleme",
        "淘寶閃購": "me.ele.ios.eleme", "eleme": "me.ele.ios.eleme", "ele.me": "me.ele.ios.eleme",
        "大众点评": "com.dianping.dpscope", "大眾點評": "com.dianping.dpscope",
        "点评": "com.dianping.dpscope", "點評": "com.dianping.dpscope", "dianping": "com.dianping.dpscope",
        "小红书": "com.xingin.discover", "小紅書": "com.xingin.discover", "红书": "com.xingin.discover",
        "紅書": "com.xingin.discover", "xiaohongshu": "com.xingin.discover", "rednote": "com.xingin.discover",
        "red": "com.xingin.discover",
        "抖音": "com.ss.iphone.ugc.Aweme", "douyin": "com.ss.iphone.ugc.Aweme",
        "快手": "com.jiangjia.gif", "kuaishou": "com.jiangjia.gif",
        "哔哩哔哩": "tv.danmaku.bilianime", "嗶哩嗶哩": "tv.danmaku.bilianime",
        "b站": "tv.danmaku.bilianime", "b 站": "tv.danmaku.bilianime", "小破站": "tv.danmaku.bilianime",
        "bilibili": "tv.danmaku.bilianime",
        "微博": "com.sina.weibo", "新浪微博": "com.sina.weibo", "weibo": "com.sina.weibo",
        "知乎": "com.zhihu.ios", "zhihu": "com.zhihu.ios",
        "闲鱼": "com.taobao.fleamarket", "閒魚": "com.taobao.fleamarket", "xianyu": "com.taobao.fleamarket",
        "高德": "com.autonavi.amap", "高德地图": "com.autonavi.amap", "高德地圖": "com.autonavi.amap",
        "amap": "com.autonavi.amap",
        "百度地图": "com.baidu.map", "百度地圖": "com.baidu.map", "baidu maps": "com.baidu.map",
        "滴滴": "com.xiaojukeji.didi", "滴滴出行": "com.xiaojukeji.didi", "didi": "com.xiaojukeji.didi",
        "12306": "cn.12306.rails12306", "铁路12306": "cn.12306.rails12306", "鐵路12306": "cn.12306.rails12306",
        "railway 12306": "cn.12306.rails12306", "railway12306": "cn.12306.rails12306",
        "携程": "ctrip.com", "攜程": "ctrip.com", "携程旅行": "ctrip.com", "攜程旅行": "ctrip.com",
        "ctrip": "ctrip.com", "trip.com": "ctrip.com",
        "网易云": "com.netease.cloudmusic", "網易雲": "com.netease.cloudmusic",
        "网易云音乐": "com.netease.cloudmusic", "網易雲音樂": "com.netease.cloudmusic",
        "netease cloud music": "com.netease.cloudmusic",
        "qq音乐": "com.tencent.QQMusic", "qq音樂": "com.tencent.QQMusic",
        "qq 音乐": "com.tencent.QQMusic", "qq music": "com.tencent.QQMusic",
        "qq": "com.tencent.mqq",
        "钉钉": "com.laiwang.DingTalk", "釘釘": "com.laiwang.DingTalk", "dingtalk": "com.laiwang.DingTalk",
        "飞书": "com.bytedance.ee.lark", "飛書": "com.bytedance.ee.lark",
        "feishu": "com.bytedance.ee.lark", "lark": "com.bytedance.ee.lark",
        "企业微信": "com.tencent.ww", "企業微信": "com.tencent.ww", "企微": "com.tencent.ww",
        "wecom": "com.tencent.ww",
        "百度": "com.baidu.BaiduMobile", "baidu": "com.baidu.BaiduMobile",
        "腾讯视频": "com.tencent.live4iphone", "騰訊視頻": "com.tencent.live4iphone",
        "tencent video": "com.tencent.live4iphone",
        "爱奇艺": "com.qiyi.iphone", "愛奇藝": "com.qiyi.iphone", "iqiyi": "com.qiyi.iphone",
        "优酷": "com.youku.YouKu", "優酷": "com.youku.YouKu", "youku": "com.youku.YouKu",
        "腾讯会议": "com.tencent.meeting", "騰訊會議": "com.tencent.meeting",
        "tencent meeting": "com.tencent.meeting", "voov": "com.tencent.meeting",
        "豆包": "com.bot.fs", "doubao": "com.bot.fs",
        "deepseek": "com.deepseek.chat", "深度求索": "com.deepseek.chat",
        "剪映": "com.lemon.lv", "capcut": "com.lemon.lv",
        "百度网盘": "com.baidu.netdisk", "百度網盤": "com.baidu.netdisk",
        "酷狗": "com.kugou.kugou1002", "酷狗音乐": "com.kugou.kugou1002", "酷狗音樂": "com.kugou.kugou1002",
        "汽水音乐": "com.luna.music", "汽水音樂": "com.luna.music",

        // Popular global / English apps
        "chatgpt": "com.openai.chat", "gpt": "com.openai.chat",
        "claude": "com.anthropic.claude",
        "notion": "notion.id",
        "youtube": "com.google.ios.youtube", "油管": "com.google.ios.youtube", "yt": "com.google.ios.youtube",
        "x": "com.atebits.Tweetie2", "twitter": "com.atebits.Tweetie2", "推特": "com.atebits.Tweetie2",
        "instagram": "com.burbn.instagram", "ig": "com.burbn.instagram", "ins": "com.burbn.instagram",
        "whatsapp": "net.whatsapp.WhatsApp",
        "telegram": "ph.telegra.Telegraph", "电报": "ph.telegra.Telegraph", "電報": "ph.telegra.Telegraph", "tg": "ph.telegra.Telegraph",
        "spotify": "com.spotify.client",
        "tiktok": "com.zhiliaoapp.musically",
        "chrome": "com.google.chrome.ios", "google chrome": "com.google.chrome.ios",
        "谷歌浏览器": "com.google.chrome.ios", "谷歌瀏覽器": "com.google.chrome.ios",
        "gmail": "com.google.Gmail", "谷歌邮箱": "com.google.Gmail", "谷歌郵箱": "com.google.Gmail",
        "google maps": "com.google.Maps", "谷歌地图": "com.google.Maps", "谷歌地圖": "com.google.Maps",
        "slack": "com.tinyspeck.chatlyio",
        "discord": "com.hammerandchisel.discord",
        "netflix": "com.netflix.Netflix", "奈飞": "com.netflix.Netflix", "網飛": "com.netflix.Netflix",
        "reddit": "com.reddit.Reddit",
        "uber": "com.ubercab.UberClient", "优步": "com.ubercab.UberClient",
        "uber eats": "com.ubercab.UberEats",
        "amazon": "com.amazon.Amazon", "亚马逊": "com.amazon.Amazon", "亞馬遜": "com.amazon.Amazon",
        "zoom": "us.zoom.videomeetings",
        "teams": "com.microsoft.skype.teams", "microsoft teams": "com.microsoft.skype.teams",
        "outlook": "com.microsoft.Office.Outlook", "microsoft outlook": "com.microsoft.Office.Outlook",
        "linkedin": "com.linkedin.LinkedIn", "领英": "com.linkedin.LinkedIn", "領英": "com.linkedin.LinkedIn",
        "facebook": "com.facebook.Facebook", "脸书": "com.facebook.Facebook", "臉書": "com.facebook.Facebook",
        "messenger": "com.facebook.Messenger",
        "threads": "com.burbn.barcelona",
        "snapchat": "com.toyopagroup.picaboo",
        "pinterest": "pinterest",
        "airbnb": "com.airbnb.app", "爱彼迎": "com.airbnb.app",
        "paypal": "com.yourcompany.PPClient",
        "doordash": "doordash.DoorDashConsumer",
        "lyft": "com.zimride.instant",
        "yelp": "com.yelp.yelpiphone",
        "starbucks": "com.starbucks.mystarbucks", "星巴克": "com.starbucks.mystarbucks",
        "asana": "com.asana.Asana",
    ]

    /// Cues indicating a streaming partial is likely screen-dependent rather than a direct app launch.
    private static let screenDependentPartialCues = [
        "然后", "接着", "并且", "再", "并", "顺便", "同时", "和",
        "搜索", "搜", "查", "找", "看", "点", "按", "滑", "滚", "翻",
        "发", "写", "输入", "回复", "播放", "买", "付", "转", "删", "改", "选", "切", "关",
        " and ", " then ", " after ", " also ",
        " search", " send", " tap", " click", " type", " message", " find", " play", " scroll", " swipe",
        "?", "？",
    ]

    private static let screenIndependentPartialPrefixes = [
        "打开", "打開", "启动", "啟動", "开启", "開啟",
        "open", "launch", "start",
        "回桌面", "回到桌面", "回主屏", "回到主屏", "返回桌面", "返回主屏",
        "go home", "home screen",
    ]

    private static let settingsPageAliases: [(phrases: [String], page: String)] = [
        (["wi-fi", "wifi", "无线局域网", "无线网", "無線網路"], "wifi"),
        (["bluetooth", "蓝牙", "藍牙"], "bluetooth"),
        (["cellular", "蜂窝网络", "移动数据", "行動服務"], "cellular"),
        (["hotspot", "个人热点", "個人熱點"], "personal_hotspot"),
        (["vpn"], "vpn"),
        (["notifications", "通知"], "notifications"),
        (["sounds", "声音", "声音与触感", "聲音與觸覺回饋"], "sounds"),
        (["focus", "专注模式", "专心模式", "專注模式"], "focus"),
        (["screen time", "屏幕使用时间", "螢幕使用時間"], "screen_time"),
        (["general", "通用", "一般"], "general"),
        (["about", "关于本机", "關於本機"], "about"),
        (["software update", "软件更新", "系統更新", "軟體更新"], "software_update"),
        (["keyboard", "键盘", "鍵盤"], "keyboard"),
        (["display", "显示与亮度", "螢幕顯示與亮度"], "display"),
        (["accessibility", "辅助功能", "輔助使用"], "accessibility"),
        (["wallpaper", "墙纸", "背景圖片"], "wallpaper"),
        (["battery", "电池", "電池"], "battery"),
        (["privacy", "隐私", "隐私与安全性", "隱私權與安全性"], "privacy"),
        (["location", "定位服务", "定位服務"], "location"),
    ]

    static func resolveAppBundleID(_ rawTarget: String) -> String? {
        let cleaned = rawTarget
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: edgePunctuation)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !cleaned.contains(","), !cleaned.contains("，") else { return nil }
        if let app = KnownApps.find(cleaned) {
            return KnownApps.launchID(cleaned) ?? app.id
        }
        let lower = cleaned.lowercased()
        if let aliasID = spokenAppAliases[lower] {
            if let known = KnownApps.find(aliasID) {
                return KnownApps.launchID(known.english) ?? known.id
            }
            return aliasID
        }
        return DynamicApps.id(forName: cleaned)
    }

    static func shouldSkipScreenPrewarm(_ rawPartial: String) -> Bool {
        let stripped = stripPolitePrefixes(trimEdgePunctuation(rawPartial))
        guard !stripped.isEmpty, stripped.count <= 24, !stripped.contains("\n") else { return false }
        let lower = stripped.lowercased()
        if match(stripped) != nil { return true }
        if screenDependentPartialCues.contains(where: { lower.contains($0) }) { return false }
        return screenIndependentPartialPrefixes.contains { prefix in
            guard lower.hasPrefix(prefix) else { return false }
            if prefix.allSatisfy(\.isASCII) {
                let remainder = lower.dropFirst(prefix.count)
                return remainder.isEmpty || remainder.first?.isWhitespace == true
                    || remainder.first == "," || remainder.first == "，"
            }
            return true
        }
    }

    /// Matches a compound utterance that begins by opening an unambiguous app
    /// and continues with follow-up work inside that app (for example "打开计算器算五乘五" or
    /// "Open Notes and write buy milk"), so Fast Voice can launch the app directly without reading
    /// Poki's own screen or looping the Home button.
    static func matchLeadingAppLaunch(_ rawTranscript: String) -> (bundleID: String, remainingGoal: String)? {
        let trimmed = trimEdgePunctuation(rawTranscript)
        guard !trimmed.isEmpty, trimmed.count <= 120, !trimmed.contains("\n") else { return nil }

        let lower = trimmed.lowercased()
        if questionMarkers.contains(where: { lower.contains($0) }) { return nil }

        let clause = stripPolitePrefixes(trimmed)
        guard !clause.isEmpty, let rawTarget = extractOpenTarget(from: clause) else { return nil }
        if matchSettingsPage(rawTarget) != nil { return nil }

        var target = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in openTargetLeadingFillers {
            if let range = target.range(of: prefix, options: [.anchored, .caseInsensitive]),
               range.upperBound < target.endIndex {
                target = String(target[range.upperBound...])
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，:：")))
                break
            }
        }
        guard !target.isEmpty else { return nil }

        for candidate in leadingAppCandidates() {
            guard let range = target.range(of: candidate.name, options: [.anchored, .caseInsensitive]) else {
                continue
            }
            let afterApp = target[range.upperBound...]
            if candidate.name.allSatisfy(\.isASCII) {
                guard let first = afterApp.first, !first.isLetter, !first.isNumber else {
                    continue
                }
            }
            guard KnownApps.allowsNameMatch(candidate.name, appID: candidate.bundleID, followedBy: afterApp) else {
                continue
            }

            var remainder = String(afterApp)
            for filler in leadingAppPostMatchFillers {
                if let fillerRange = remainder.range(of: filler, options: [.anchored, .caseInsensitive]) {
                    let afterFiller = remainder[fillerRange.upperBound...]
                    if filler.allSatisfy(\.isASCII), let next = afterFiller.first, next.isLetter || next.isNumber {
                        continue
                    }
                    remainder = String(afterFiller)
                    break
                }
            }

            remainder = remainder
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，。、:：;；")))
            guard !remainder.isEmpty else { return nil }

            let remainderLower = remainder.lowercased()
            if leadingAppAlternativePrefixes.contains(where: { remainderLower.hasPrefix($0) }) {
                return nil
            }
            if let conj = leadingAppConjunctionPrefixes.first(where: { remainder.hasPrefix($0) }) {
                let afterConj = String(remainder.dropFirst(conj.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if resolveAppBundleID(afterConj) != nil {
                    return nil
                }
            }
            return (bundleID: candidate.bundleID, remainingGoal: remainder)
        }
        return nil
    }

    private static func leadingAppCandidates() -> [(name: String, bundleID: String)] {
        var seen: [String: (name: String, bundleID: String)] = [:]
        func add(name: String, bundleID: String) {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmed.lowercased()
            guard !key.isEmpty, !ambiguousLeadingAppPrefixes.contains(key) else { return }
            if seen[key] == nil {
                seen[key] = (trimmed, bundleID)
            }
        }
        for app in KnownApps.all {
            let resolvedID = KnownApps.launchID(app.english) ?? app.id
            for name in app.names {
                add(name: name, bundleID: resolvedID)
            }
        }
        for (alias, aliasID) in spokenAppAliases {
            let resolvedID = KnownApps.find(aliasID).flatMap { KnownApps.launchID($0.english) ?? $0.id } ?? aliasID
            add(name: alias, bundleID: resolvedID)
        }
        for entry in DynamicApps.uniquelyNamedUserApps {
            add(name: entry.name, bundleID: entry.id)
        }
        return seen.values.sorted { lhs, rhs in
            if lhs.name.count != rhs.name.count {
                return lhs.name.count > rhs.name.count
            }
            return lhs.name < rhs.name
        }
    }

    static func match(_ rawTranscript: String) -> Action? {
        let trimmed = trimEdgePunctuation(rawTranscript)
        guard !trimmed.isEmpty, trimmed.count <= 48, !trimmed.contains("\n") else { return nil }

        let lower = trimmed.lowercased()
        if multiStepMarkers.contains(where: { lower.contains($0) }) { return nil }
        if questionMarkers.contains(where: { lower.contains($0) }) { return nil }

        let clause = stripPolitePrefixes(trimmed)
        guard !clause.isEmpty else { return nil }
        let clauseLower = clause.lowercased()

        // The count pattern can match 一页 in 上一页. Only exact navigation commands may bypass it.
        if lower.range(of: #"\d+\s*(?:条|條|个|個|次|页|頁|screen|page|message|item)"#, options: .regularExpression) != nil {
            return matchNavigation(clauseLower)
        }

        if let quick = QuickRequest.match(clause), case .open(let bundleID) = quick {
            return .openApp(bundleID: bundleID)
        }

        if let target = extractOpenTarget(from: clause) {
            if let page = matchSettingsPage(target) {
                return .openSettingsPage(page: page)
            }
            if let bundleID = resolveAppBundleID(target) {
                return .openApp(bundleID: bundleID)
            }
            let strippedTarget = stripOpenTargetFillers(target)
            if strippedTarget != target, !strippedTarget.isEmpty {
                if let page = matchSettingsPage(strippedTarget) {
                    return .openSettingsPage(page: page)
                }
                if let bundleID = resolveAppBundleID(strippedTarget) {
                    return .openApp(bundleID: bundleID)
                }
            }
        }

        return matchNavigation(clauseLower)
    }

    private static func matchNavigation(_ clauseLower: String) -> Action? {
        guard !clauseLower.contains(","), !clauseLower.contains("，") else { return nil }

        switch clauseLower {
        case "回到主屏幕", "回主屏幕", "回主屏", "回到主屏", "回桌面", "回到桌面", "返回桌面", "返回主屏幕",
             "go home", "home", "home screen", "go to home screen":
            return .goHome

        case "返回", "返回上一页", "返回上一頁", "上一页", "上一頁", "后退", "後退",
             "back", "go back", "previous page":
            return .back

        case "向下滚动", "向下滾動", "往下滑", "往下滚", "往下滚动", "下滑", "翻下一页", "下一页", "下一頁",
             "scroll down", "swipe up", "page down":
            return .scroll(direction: "up", distance: "scroll")

        case "向上滚动", "向上滾動", "往上滑", "往上滚", "往上滚动", "上滑", "翻上一页", "回到顶部",
             "scroll up", "swipe down", "page up":
            return .scroll(direction: "down", distance: "scroll")

        default:
            return nil
        }
    }

    private static func trimEdgePunctuation(_ raw: String) -> String {
        raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: edgePunctuation)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripPolitePrefixes(_ raw: String) -> String {
        var current = raw
        for _ in 0..<2 {
            let lower = current.lowercased()
            guard let prefix = politePrefixes.first(where: { candidate in
                guard lower.hasPrefix(candidate) else { return false }
                let rest = lower.dropFirst(candidate.count)
                if candidate.allSatisfy(\.isASCII) {
                    guard let first = rest.first else { return false }
                    return first.isWhitespace || first == "," || first == "，" || first == ":" || first == "："
                }
                return !rest.isEmpty
            }) else {
                break
            }
            current = String(current.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，:：")))
        }
        return current
    }

    private static func extractOpenTarget(from clause: String) -> String? {
        let lower = clause.lowercased()
        if let openPrefix = openPrefixes.first(where: { lower.hasPrefix($0) }) {
            let target = String(clause.dropFirst(openPrefix.count))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，:：")))
            return target.isEmpty ? nil : target
        }
        // Handle ASR pause comma right after English verb ("open, Calculator").
        for verb in ["open", "launch", "start"] where lower.hasPrefix(verb) {
            let rest = clause.dropFirst(verb.count)
            if let first = rest.first, first == "," || first == "，" || first == ":" || first == "：" {
                let target = String(rest.dropFirst())
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，:：")))
                return target.isEmpty ? nil : target
            }
        }
        return nil
    }

    private static func stripOpenTargetFillers(_ raw: String) -> String {
        var current = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in openTargetLeadingFillers {
            let lower = current.lowercased()
            if lower.hasPrefix(prefix), current.count > prefix.count {
                current = String(current.dropFirst(prefix.count))
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，:：")))
                break
            }
        }
        for suffix in openTargetTrailingFillers {
            let lower = current.lowercased()
            if lower.hasSuffix(suffix), current.count > suffix.count {
                current = String(current.dropLast(suffix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        return current
    }

    private static func matchSettingsPage(_ rawTarget: String) -> String? {
        let lower = rawTarget.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = lower
            .replacingOccurrences(of: "settings", with: "")
            .replacingOccurrences(of: "设置", with: "")
            .replacingOccurrences(of: "設定", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSettingsWord = lower.contains("settings") || lower.contains("设置") || lower.contains("設定")
        guard hasSettingsWord, !stripped.isEmpty else { return nil }
        for entry in settingsPageAliases where entry.phrases.contains(stripped) {
            return entry.page
        }
        return nil
    }
}

/// Fast Voice action executor running strictly on Poki's in-process PokiCore runner.
/// Supports read-only partial prewarming, conservative deterministic fast paths, low/no-thinking
/// streaming line-by-line execution via shared `PokiCore.SingleLineActionParser`, per-line
/// input dispatch, generation-scoped cancellation/re-entry isolation, and silent completion with
/// zero TTS playback or spoken summary.
@MainActor
final class FastVoiceActions {
    typealias ToolRunner = @MainActor (_ name: String, _ argumentsJSON: String) async -> PokiCore.ToolAnswer
    typealias OpenLinkHandler = @MainActor (URL) async -> Bool
    typealias StreamTurnHandler = @MainActor (
        _ selection: FastVoiceModelSelection,
        _ systemPrompt: String,
        _ messages: [PiSwiftAI.Message],
        _ cancel: CancellationToken
    ) async throws -> AsyncStream<FastVoiceStreamEvent>

    static let defaultPrewarmTTL: TimeInterval = 6.0
    static let defaultTurnTimeout: Duration = .seconds(25)

    // Reuse the standard PokiCore tree depth (full on regular apps, depth 50 / children 300 on
    // heavy-list apps like Xiaohongshu) instead of the shallow depth-16 Fast Voice cap that cropped
    // deep bottom navigation bars and forced blind coordinate guesses.
    private static let fastLightLookArgs = #"{"light":false,"full":false,"picture":true}"#
    private static let fastLightNoPictureLookArgs = #"{"light":false,"full":false,"picture":false}"#

    private static let systemPrompt = """
    Poki Fast Voice. Output ONLY one action per line, zero prose or markdown:
    tap <ref> | tap @"<exact_label>" | tap <x> <y>
    type "<text>" [ref <ref>]
    key return|enter|delete|backspace|tab|space|escape
    scroll down|up [short|long]
    swipe up|down|left|right [short|long|scroll]
    scroll_to "<text>"
    back
    button home|volume_up|volume_down
    launch <bundle_id_or_name>
    wait <0..3000>
    done
    Rules:
    - To open an app, output `launch <app_name_or_bundle_id>` directly (works even when Poki is in front). Never press `button home` to open an app.
    - Never output `launch` for an app that is already in front in Current screen.
    - Output strictly ONE `tap` per line; never put two refs on one `tap` line (two numbers after `tap` are parsed as raw screen coordinates).
    - On Calculator and numeric keypads, use the exact quoted key label, e.g. `tap @"1"`, for each digit. A bare number is a ref, not a digit. Refs can change after a read.
    - For bottom navigation use the listed tab ref or its exact quoted label (including any badge). Never guess a neighboring tab or a coordinate below it.
    - When continuing from an existing on-screen result (for example "再加"/"在加"/"继续" in Calculator), act directly on the current value instead of tapping `AC`/Clear first unless asked to clear or start over. If `Completed actions` already performed the requested keys, output `done` instead of clearing or repeating.
    - On a stable screen (keypad, checkboxes, form controls), output consecutive `tap`/`key` lines for that screen in one reply, then `done` if complete.
    - Use `type "<text>" ref <ref>` on the intended input field. For typing only, end with `done`. Never submit unless requested. Never tap the microphone to enter text.
    - When asked to send, tap the visible send button or keyboard send key once, then output `done`. Never guess a label, coordinate, or Return shortcut.
    - If the send control is not visible yet, end the reply immediately after `type` without `done`. Choose the control from the returned screen. Do not refocus the field, retype, or check the result.
    - For search use `key return`. For a line break use `key enter`. For a form tap its exact submit button. Never use a send action for a line break or form.
    - If an input bar is in voice-input mode with no text field listed, tap the text/keyboard switch button first so the next screen shows the text field.
    - If a step opens a new screen and more actions are needed, stop the reply there. Never guess refs for the next screen.
    - Prefer `tap <ref>` or `tap @"<exact_label>"` whenever an element is listed. Brackets `[x,y,w,h]` are top-left plus size; attached screenshots are 1 px = 1 screen point, so if tapping by screenshot coordinate when no ref exists, aim at the visual center (never the left/right bezel edge or the bottom Home Indicator bar `y > height - 34`).
    - For open-ended scrolling, request one scroll per turn until interrupted, without emitting `done`. For a finite goal (including a count or a target to find), output `done` after the final step.
    - End the request with `done` immediately after the last requested action. Never add a step or another turn to check the result.
    """

    private struct PrewarmedScreen {
        let answer: PokiCore.ToolAnswer
        let timestamp: TimeInterval
        let generation: UInt64
    }

    struct ModelInputDiagnostic: Equatable, Sendable {
        let round: Int
        let app: String?
        let imageSent: Bool
        let imageWidth: Int?
        let imageHeight: Int?
        let imageQuality: Double?
        let imageBytes: Int?
        let imageOmittedReason: String?
        let listedElementCount: Int
        let omittedElementCount: Int
    }

    struct ActionTargetDiagnostic: Sendable {
        let round: Int
        let app: String?
        let actionKind: String
        let ref: Int?
        let point: (x: Int, y: Int)?
        let controlType: String?
        let rawLabel: String?
        let labelSource: String
        let isPasscodeOrSecureScreen: Bool
        let isHighRiskScreen: Bool
        let isStaleDecisionScreen: Bool
        let reason: String
        let forceRedact: Bool

        func redactedForSafetyRefusal() -> ActionTargetDiagnostic {
            ActionTargetDiagnostic(
                round: round,
                app: app,
                actionKind: actionKind,
                ref: ref,
                point: point,
                controlType: controlType,
                rawLabel: nil,
                labelSource: "redacted",
                isPasscodeOrSecureScreen: isPasscodeOrSecureScreen,
                isHighRiskScreen: true,
                isStaleDecisionScreen: isStaleDecisionScreen,
                reason: reason,
                forceRedact: true
            )
        }
    }

    // Only emit catalog names and fixed categories. Model lines, labels, key values,
    // tool errors and transcripts can all contain private text.
    var decisionLog: (@MainActor (String) -> Void)?
    /// Local-only private turn diagnostic hook: emitted only after the turn outcome is resolved so
    /// payment or safety refusals force full redaction before anything is persisted to disk.
    var onTurnGoalResolved: (@MainActor (_ modelGoalSent: String?, _ modelRemainingGoal: String?, _ fastPathKind: String?, _ forceRedact: Bool) -> Void)?
    /// Local-only diagnostic hook: receives per-round model input metadata (real JPEG dimensions,
    /// encoding quality, element counts; never raw image bytes or screen text).
    var onModelInputBuilt: (@MainActor (ModelInputDiagnostic) -> Void)?
    /// Local-only diagnostic hook: receives the action-time target control label resolved strictly
    /// from `decisionScreen` before execution (never guessed or backfilled from post-action screens).
    var onActionTargetResolved: (@MainActor (ActionTargetDiagnostic) -> Void)?

    private static func decisionTarget(_ action: JSON, screen: PokiCore.ToolAnswer) -> String {
        let bundle = launchBundleID(in: action) ?? screen.readApp ?? ""
        let app = KnownApps.find(bundle)?.english.replacingOccurrences(of: " ", with: "_") ?? "unknown"
        guard let ref = action["tap"]?.int ?? action["tap"]?["ref"]?.int ?? action["ref"]?.int else {
            return app
        }
        for line in screen.text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let row = parseNumberedElementRow(trimmed), row.ref == ref else { continue }
            let role = row.rest.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            if bundle.lowercased() == "com.apple.calculator", role == "Key" || role == "Button" {
                let parts = row.rest.split(separator: "\"", maxSplits: 2, omittingEmptySubsequences: false)
                if parts.count == 3 {
                    switch parts[1] {
                    case "乘", "乘以", "×", "multiply": return app + ".multiply"
                    case "等于", "等於", "=", "equals": return app + ".equals"
                    case "全部清除", "清除", "AC", "C": return app + ".clear"
                    default: break
                    }
                }
            }
            return app + "." + (interactiveRowTypes.contains(role) || role == "Key" ? role : "control")
        }
        return app + ".unknown_control"
    }

    /// Emits only numeric element ref and integer logical point coordinates (never labels, text, or private values).
    private static func decisionLocation(_ action: JSON, screen: PokiCore.ToolAnswer) -> String {
        let ref = action["tap"]?.int ?? action["tap"]?["ref"]?.int ?? action["ref"]?.int
        var point: (x: Int, y: Int)?
        if let arr = action["tap"]?.array, arr.count >= 2,
           let x = arr[0].double, let y = arr[1].double {
            point = (Int(x.rounded()), Int(y.rounded()))
        } else if case .object(let tapObj) = action["tap"],
                  let x = tapObj["x"]?.double, let y = tapObj["y"]?.double {
            point = (Int(x.rounded()), Int(y.rounded()))
        } else if let ref {
            point = rowCenterPoint(for: ref, in: screen.text)
        }
        var parts: [String] = []
        if let ref { parts.append("ref=\(ref)") }
        if let point { parts.append("pt=\(point.x),\(point.y)") }
        return parts.isEmpty ? "" : " " + parts.joined(separator: " ")
    }

    private static func rowCenterPoint(for ref: Int, in screenText: String) -> (x: Int, y: Int)? {
        for rawLine in screenText.split(separator: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let row = parseNumberedElementRow(trimmed), row.ref == ref else { continue }
            if let open = row.rest.lastIndex(of: "["),
               let close = row.rest[open...].firstIndex(of: "]") {
                let nums = row.rest[row.rest.index(after: open)..<close]
                    .split(separator: ",")
                    .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                if nums.count == 4 {
                    return (Int((nums[0] + nums[2] / 2).rounded()), Int((nums[1] + nums[3] / 2).rounded()))
                }
            }
            if let open = row.rest.lastIndex(of: "("),
               let close = row.rest[open...].firstIndex(of: ")") {
                let nums = row.rest[row.rest.index(after: open)..<close]
                    .split(separator: ",")
                    .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                if nums.count == 2 {
                    return (Int(nums[0].rounded()), Int(nums[1].rounded()))
                }
            }
            return nil
        }
        return nil
    }

    private func modelSupportsImages() -> Bool {
        (resolveModelOverride?() ?? Self.resolveFastModel(in: storage))?.model.input.contains(.image) ?? false
    }

    private static func lookArgs(supportsImages: Bool) -> String {
        supportsImages ? fastLightLookArgs : fastLightNoPictureLookArgs
    }

    private func logLaunchDecision(_ bundle: String, answer: PokiCore.ToolAnswer) {
        let app = KnownApps.find(bundle)?.english.replacingOccurrences(of: " ", with: "_") ?? "unknown"
        let reason = Self.decisionReason(answer)
        decisionLog?("round=0 action=launch target=\(app) reason=\(reason)")
    }

    private static func decisionReason(_ answer: PokiCore.ToolAnswer) -> String {
        if answer.manualUnlockRequired { return "locked" }
        if answer.automationAuthorizationDeclined { return "declined" }
        if answer.waitingForOwner { return "waiting_for_owner" }
        guard answer.isError else { return "none" }
        let text = toolStatusText(answer.text)
        if text.hasPrefix("cancelled:") { return "cancelled" }
        if text.contains("owner declined") { return "declined" }
        if text.contains("approval_required") { return "approval_required" }
        if text.contains("could not verify live target") { return "verification_unavailable" }
        if text.contains("foreground app changed") { return "app_changed" }
        if text.contains("target_changed") || text.contains("recovered screen or draft could not be confirmed") {
            return "target_changed"
        }
        if text.contains("not_hittable") { return "not_hittable" }
        if text.contains("not in the latest read") { return "stale_ref" }
        if text.contains("screen evidence") { return "missing_screen" }
        if text.contains("busy") || text.contains("runner is still") { return "busy" }
        return hasNotSentMarker(text) ? "not_sent" : "tool_error"
    }

    /// Per-run in-memory cache of non-sign-in API keys so multi-round Fast Voice turns do not
    /// repeat synchronous Keychain reads on rounds 2..N. Cleared at run start and on cancellation.
    private final class SessionCredentialCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entry: (provider: ModelProvider, piProvider: String, key: String)?

        func key(for provider: ModelProvider, piProvider: String) -> String? {
            lock.withLock {
                guard let entry, entry.provider == provider, entry.piProvider == piProvider else { return nil }
                return entry.key
            }
        }

        func store(_ key: String, for provider: ModelProvider, piProvider: String) {
            lock.withLock { entry = (provider, piProvider, key) }
        }

        func clear() {
            lock.withLock { entry = nil }
        }
    }

    private let storage: PokiStorage
    private let tool: ToolRunner
    private let openLink: OpenLinkHandler?
    private let streamTurn: StreamTurnHandler
    private let resolveModelOverride: (@MainActor () -> FastVoiceModelSelection?)?
    private let onCancelOperation: (@MainActor () -> Void)?
    private let prewarmTTL: TimeInterval
    private let uptime: @Sendable () -> TimeInterval
    /// Stable per-session routing and prompt-cache identifier reused across turns and rounds
    /// within the same voice session instead of minting a fresh random UUID per request.
    let voiceSessionID: String
    private let credentialCache = SessionCredentialCache()

    /// Incremented on every interruption or new `run(...)` so superseded runs cannot
    /// dispatch pending actions after awaiting a model stream or approval prompt.
    private var activeGeneration: UInt64 = 0
    private var activeRunGeneration: UInt64?
    private var permanentlyCancelled = false
    private var prewarmTask: Task<PrewarmedScreen?, Never>?
    private var prewarmOperationCancel: PhoneOperationCancellation?
    private var cachedPrewarm: PrewarmedScreen?
    private var activeStreamCancel: CancellationToken?
    private var activeOperationCancel: PhoneOperationCancellation?
    /// Non-sensitive session-scoped memory of the app last operated in the immediately preceding
    /// Fast Voice turn so follow-up utterances ("再加13"/"在加13") continue on the current result
    /// rather than clearing it first. Cleared on interruption.
    private var lastCompletedTurnApp: String?

    init(
        storage: PokiStorage = .live,
        prewarmTTL: TimeInterval = FastVoiceActions.defaultPrewarmTTL,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sessionID: String? = nil,
        tool: @escaping ToolRunner,
        openLink: OpenLinkHandler? = nil,
        resolveModel: (@MainActor () -> FastVoiceModelSelection?)? = nil,
        streamTurn: StreamTurnHandler? = nil,
        onCancelOperation: (@MainActor () -> Void)? = nil
    ) {
        self.storage = storage
        self.prewarmTTL = prewarmTTL
        self.uptime = uptime
        let resolvedSessionID = (sessionID?.isEmpty == false)
            ? sessionID!
            : "fast-voice-\(UUID().uuidString.prefix(8).lowercased())"
        self.voiceSessionID = resolvedSessionID
        self.tool = tool
        self.openLink = openLink
        self.resolveModelOverride = resolveModel
        self.onCancelOperation = onCancelOperation
        let cache = self.credentialCache
        if let streamTurn {
            self.streamTurn = streamTurn
        } else {
            self.streamTurn = { [storage] selection, systemPrompt, messages, cancel in
                try await Self.liveStreamTurn(
                    selection: selection,
                    systemPrompt: systemPrompt,
                    messages: messages,
                    sessionID: resolvedSessionID,
                    credentialCache: cache,
                    cancel: cancel,
                    storage: storage
                )
            }
        }
    }

    /// Resolves the active chat/voice model configured in Poki for fast streaming actions.
    static func resolveFastModel(in storage: PokiStorage = .live) -> FastVoiceModelSelection? {
        guard ModelKeys.hasUsableKey(in: storage) else { return nil }
        let provider = ModelKeys.selectedProvider(in: storage)
        var modelID = ModelKeys.selectedModel(in: storage)
        let lower = modelID.lowercased()
        if lower.contains("realtime") || lower.contains("native-audio") || lower.hasSuffix("-audio") {
            if let fallback = provider.models(in: storage).first(where: {
                let candidate = $0.id.lowercased()
                return !candidate.contains("realtime") && !candidate.contains("audio")
            }) {
                modelID = fallback.id
            }
        }
        guard let model = provider.piModel(modelID, storage: storage) else { return nil }
        let thinking = fastThinkingLevel(for: model)
        return FastVoiceModelSelection(
            provider: provider,
            model: model,
            thinkingLevel: thinking,
            apiReasoning: apiThinkingLevel(from: thinking)
        )
    }

    /// Selects the lowest-latency valid thinking level across direct and OpenRouter-prefixed models.
    nonisolated static func fastThinkingLevel(for model: PiSwiftAI.Model) -> PiSwiftAgent.ThinkingLevel {
        guard model.reasoning else { return .off }
        let lower = model.id.lowercased()
        let slug = lower.split(separator: "/").last.map(String.init) ?? lower
        if slug.hasPrefix("deepseek") || slug.hasPrefix("gpt-6.1-terra") || slug.hasPrefix("gpt-6-luna")
            || slug.hasPrefix("gpt-5-nano") || slug.hasPrefix("gpt-4o-mini") {
            return .off
        }
        if slug.hasPrefix("gemini-4-hydrogen") || slug.hasPrefix("gemini-4-carbon")
            || slug.hasPrefix("gemini-3.5-flash") || slug.hasPrefix("gemini-2.5-flash") {
            return .minimal
        }
        return VoiceLocalExecutor.preferredThinkingLevel(for: model)
    }

    /// Applies fast no-thinking payload normalization for OpenAI / Codex Responses models, sticky
    /// session headers, and OpenRouter latency sorting across Fast Voice requests.
    nonisolated static func fastStreamOptions(
        _ original: SimpleStreamOptions,
        provider: ModelProvider,
        model: PiSwiftAI.Model,
        thinkingLevel: PiSwiftAgent.ThinkingLevel,
        sessionID: String? = nil
    ) -> SimpleStreamOptions {
        var options = PiLoop.routerFlashOptions(original, provider: provider, id: model.id)
        options = PiLoop.openAITerraOffOptions(options, provider: provider, model: model, thinkingLevel: thinkingLevel)
        options.headers = PiLoop.openRouterSessionHeaders(provider: provider, sessionID: sessionID, headers: options.headers)
        guard provider == .openrouter else { return options }
        if thinkingLevel == .off {
            options.reasoning = nil
        }
        let previous = options.onPayload
        options.onPayload = { payload in
            let input = try await previous?(payload) ?? payload
            guard var body = try JSONSerialization.jsonObject(with: Data(input.json.utf8)) as? [String: Any] else {
                throw CocoaError(.propertyListReadCorrupt)
            }
            if thinkingLevel == .off {
                body.removeValue(forKey: "reasoning_effort")
                body["reasoning"] = ["effort": "none", "exclude": true] as [String: Any]
            }
            var routing = body["provider"] as? [String: Any] ?? [:]
            routing["sort"] = "latency"
            body["provider"] = routing
            let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            return PayloadSnapshot(json: String(decoding: data, as: UTF8.self))
        }
        return options
    }

    nonisolated static func apiThinkingLevel(from level: PiSwiftAgent.ThinkingLevel) -> PiSwiftAI.ThinkingLevel? {
        switch level {
        case .off: nil
        case .minimal: .minimal
        case .low: .low
        case .medium: .medium
        case .high: .high
        case .xhigh: .xhigh
        case .max: .max
        }
    }

    /// Read-only lightweight screen prewarm triggered during streaming partial transcripts.
    /// Never dispatches `do`, skips screen-independent app-launch/home prefixes, and runs at most once per turn.
    func prewarm(_ partial: String) async {
        let cleaned = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !permanentlyCancelled, activeRunGeneration == nil, cleaned.count >= 2 else { return }
        guard !FastVoiceFastPath.shouldSkipScreenPrewarm(cleaned) else { return }
        let generation = activeGeneration
        if let existing = cachedPrewarm,
           existing.generation == generation,
           uptime() - existing.timestamp < prewarmTTL {
            return
        }
        if prewarmTask != nil { return }

        let lookArgs = Self.lookArgs(supportsImages: modelSupportsImages())
        let opCancel = PhoneOperationCancellation()
        prewarmOperationCancel = opCancel
        let task = Task<PrewarmedScreen?, Never> { @MainActor [weak self, opCancel] in
            guard let self, !self.permanentlyCancelled, self.activeGeneration == generation, !opCancel.isCancelled else {
                return nil
            }
            let answer = await PhoneOperationCancellation.$current.withValue(opCancel) {
                await self.tool("look", lookArgs)
            }
            guard !Task.isCancelled,
                  !opCancel.isCancelled,
                  !self.permanentlyCancelled,
                  self.activeGeneration == generation,
                  !answer.isError,
                  !answer.waitingForOwner else {
                return nil
            }
            return PrewarmedScreen(answer: answer, timestamp: self.uptime(), generation: generation)
        }
        prewarmTask = task
        let result = await task.value
        if prewarmTask == task {
            prewarmTask = nil
            prewarmOperationCancel = nil
        }
        if !permanentlyCancelled, activeGeneration == generation, let result {
            cachedPrewarm = result
        }
    }

    private func cancelInFlightPrewarm() {
        prewarmOperationCancel?.cancel()
        prewarmOperationCancel = nil
        prewarmTask?.cancel()
        prewarmTask = nil
        cachedPrewarm = nil
    }

    func cancel() {
        permanentlyCancelled = true
        interruptCurrentTurn()
        onCancelOperation?()
    }

    func interruptCurrentTurn() {
        activeGeneration &+= 1
        activeRunGeneration = nil
        cancelInFlightPrewarm()
        activeStreamCancel?.cancel()
        activeStreamCancel = nil
        activeOperationCancel?.cancel()
        activeOperationCancel = nil
        lastCompletedTurnApp = nil
        credentialCache.clear()
    }

    /// Executes the finalized utterance through deterministic fast path or streaming line-by-line
    /// model dispatch. Supersedes any earlier in-flight run and propagates cancellation to in-flight
    /// PokiCore operations via `PhoneOperationCancellation`.
    func run(
        _ transcript: String,
        onEvent: @escaping @MainActor (FastVoiceActionEvent) -> Void
    ) async -> FastVoiceRunOutcome {
        let goal = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty else { return .completed }
        guard !permanentlyCancelled, !Task.isCancelled else { return .cancelled }

        let supersedingPriorRun = activeRunGeneration != nil
        let priorPrewarmGeneration = activeGeneration

        if supersedingPriorRun {
            interruptCurrentTurn()
        } else {
            activeGeneration &+= 1
            credentialCache.clear()
        }
        let myGeneration = activeGeneration
        let opCancel = PhoneOperationCancellation()
        activeRunGeneration = myGeneration
        activeOperationCancel = opCancel
        defer {
            if activeRunGeneration == myGeneration {
                activeRunGeneration = nil
            }
            if activeOperationCancel === opCancel {
                activeOperationCancel = nil
            }
        }

        if let fastAction = FastVoiceFastPath.match(goal) {
            if let outcome = await executeFastPath(
                fastAction,
                generation: myGeneration,
                opCancel: opCancel,
                onEvent: onEvent
            ) {
                if outcome != .cancelled {
                    let forceRedact = Self.requiresSensitiveDiagnosticRedaction(
                        outcome: outcome,
                        goal: goal,
                        remainingGoal: nil
                    )
                    onTurnGoalResolved?(nil, nil, Self.fastPathKindName(fastAction), forceRedact)
                }
                return outcome
            }
            guard isCurrentRun(myGeneration, opCancel: opCancel) else { return .cancelled }
        }

        var initialScreen: PokiCore.ToolAnswer?
        var initialCompletedActions: [String] = []
        var initialLaunchedApp: (bundleID: String, remainingGoal: String)?
        if let leading = FastVoiceFastPath.matchLeadingAppLaunch(goal) {
            let bundleID = leading.bundleID
            let action: JSON = ["launch": ["bundle": .string(bundleID)]]
            switch await performDirectAction(
                action, kind: "launch", needsScreen: true, generation: myGeneration, opCancel: opCancel, onEvent: onEvent
            ) {
            case .terminal(let outcome):
                if outcome != .cancelled {
                    let forceRedact = Self.requiresSensitiveDiagnosticRedaction(
                        outcome: outcome,
                        goal: goal,
                        remainingGoal: leading.remainingGoal
                    )
                    onTurnGoalResolved?(goal, leading.remainingGoal, nil, forceRedact)
                }
                return outcome
            case .sent(let screen):
                initialScreen = screen
                initialCompletedActions = ["launch \(bundleID)"]
                initialLaunchedApp = (bundleID: bundleID, remainingGoal: leading.remainingGoal)
            }
            guard isCurrentRun(myGeneration, opCancel: opCancel) else { return .cancelled }
        }

        let turnGoalIsSensitive = FastVoiceDiagnosticSanitizer.isSensitiveTurnGoal(
            goal: goal,
            remainingGoal: initialLaunchedApp?.remainingGoal
        )
        let loopResult = await runStreamingLoop(
            goal: goal,
            generation: myGeneration,
            prewarmGeneration: (supersedingPriorRun || initialScreen != nil) ? nil : priorPrewarmGeneration,
            opCancel: opCancel,
            initialScreen: initialScreen,
            initialCompletedActions: initialCompletedActions,
            initialLaunchedApp: initialLaunchedApp,
            turnGoalIsSensitive: turnGoalIsSensitive,
            onEvent: onEvent
        )
        guard isCurrentRun(myGeneration, opCancel: opCancel) else { return .cancelled }
        let outcome = loopResult.outcome
        let forceRedactTurn = turnGoalIsSensitive
            || loopResult.triggeredSafetyRefusal
            || Self.requiresSensitiveDiagnosticRedaction(
                outcome: outcome,
                goal: goal,
                remainingGoal: initialLaunchedApp?.remainingGoal
            )
        for targetDiag in loopResult.actionTargets {
            let finalized = forceRedactTurn ? targetDiag.redactedForSafetyRefusal() : targetDiag
            onActionTargetResolved?(finalized)
        }
        if outcome != .cancelled {
            onTurnGoalResolved?(goal, initialLaunchedApp?.remainingGoal, nil, forceRedactTurn)
        }
        return outcome
    }

    // MARK: - Run Ownership & Scoped Tool Invocation

    private func isCurrentRun(_ generation: UInt64, opCancel: PhoneOperationCancellation) -> Bool {
        !permanentlyCancelled
            && activeGeneration == generation
            && activeRunGeneration == generation
            && !opCancel.isCancelled
            && !Task.isCancelled
    }

    private func invokeTool(
        _ name: String,
        arguments: String,
        generation: UInt64,
        opCancel: PhoneOperationCancellation
    ) async -> PokiCore.ToolAnswer? {
        guard isCurrentRun(generation, opCancel: opCancel) else { return nil }
        let answer = await PhoneOperationCancellation.$current.withValue(opCancel) {
            await tool(name, arguments)
        }
        guard isCurrentRun(generation, opCancel: opCancel) else { return nil }
        return answer
    }

    // MARK: - Deterministic Fast Path

    private func executeFastPath(
        _ action: FastVoiceFastPath.Action,
        generation: UInt64,
        opCancel: PhoneOperationCancellation,
        onEvent: @escaping @MainActor (FastVoiceActionEvent) -> Void
    ) async -> FastVoiceRunOutcome? {
        let input: JSON
        let kind: String
        switch action {
        case .openSettingsPage(let page):
            guard let route = VoiceApps.settingsPages[page],
                  let openLink,
                  let url = URL(string: "App-prefs:\(route)") else {
                return nil
            }
            cancelInFlightPrewarm()
            guard isCurrentRun(generation, opCancel: opCancel) else { return .cancelled }
            let opened = await openLink(url)
            guard isCurrentRun(generation, opCancel: opCancel) else { return .cancelled }
            guard opened else { return Self.actionFailure("launch") }
            let openedAt = uptime()
            onEvent(.stateChanged(isTyping: false))
            onEvent(.inputCommitted(isTyping: false, completedAtUptime: openedAt))
            return .completed
        case .openApp(let bundleID):
            input = ["launch": ["bundle": .string(bundleID)]]
            kind = "launch"
        case .goHome:
            input = ["button": "home"]
            kind = "button"
        case .back:
            input = ["back": true]
            kind = "back"
        case .scroll(let direction, let distance):
            input = ["swipe": ["direction": .string(direction), "distance": .string(distance)]]
            kind = "swipe"
        }
        switch await performDirectAction(
            input, kind: kind, needsScreen: false, generation: generation, opCancel: opCancel, onEvent: onEvent
        ) {
        case .terminal(let outcome): return outcome
        case .sent: return .completed
        }
    }

    private enum DirectActionResult {
        case sent(PokiCore.ToolAnswer)
        case terminal(FastVoiceRunOutcome)
    }

    private func performDirectAction(
        _ input: JSON,
        kind: String,
        needsScreen: Bool,
        generation: UInt64,
        opCancel: PhoneOperationCancellation,
        onEvent: @escaping @MainActor (FastVoiceActionEvent) -> Void
    ) async -> DirectActionResult {
        cancelInFlightPrewarm()
        onEvent(.stateChanged(isTyping: false))
        var fields: [String: JSON] = [
            "actions": .array([input]),
            "light": .bool(!needsScreen),
            "picture": .bool(needsScreen && modelSupportsImages()),
        ]
        if !needsScreen {
            fields["fast_voice_dispatch_only"] = true
        }
        guard let answer = await invokeTool(
            "do", arguments: JSON.object(fields).serialized(), generation: generation, opCancel: opCancel
        ) else { return .terminal(.cancelled) }
        if let stop = terminalControlOutcome(from: answer, generation: generation, opCancel: opCancel) {
            return .terminal(stop)
        }
        if let bundle = Self.launchBundleID(in: input) {
            logLaunchDecision(bundle, answer: answer)
        }
        let lostRead = Self.lostReadAfterInput(answer)
        if answer.isError && !lostRead { return .terminal(Self.actionFailure(kind)) }
        if Self.hasConfirmedDeviceInput(answer) {
            onEvent(.inputCommitted(isTyping: false, completedAtUptime: answer.actionFinishedUptime))
        }
        return lostRead ? .terminal(.dispatched) : .sent(answer)
    }

    // MARK: - Streaming Line-by-Line Model Execution

    private enum QueuedStreamItem: Sendable {
        case line(ParsedActionLine)
        case diverged(String)
        case error(String)
        case finished(FastVoiceStreamFinishReason)
    }

    @MainActor
    private final class TurnDiagnosticBuffer {
        var targets: [ActionTargetDiagnostic] = []
        var triggeredSafetyRefusal = false

        func append(_ diag: ActionTargetDiagnostic) {
            if FastVoiceDiagnosticSanitizer.isRefusedOrStaleReason(diag.reason) {
                triggeredSafetyRefusal = true
            }
            if targets.count == FastVoicePrivateTurnDiagnosticLog.maxStoredStepEntries {
                targets.removeFirst()
            }
            targets.append(diag)
        }
    }

    private struct StreamingLoopResult {
        let outcome: FastVoiceRunOutcome
        let actionTargets: [ActionTargetDiagnostic]
        let triggeredSafetyRefusal: Bool
    }

    private func runStreamingLoop(
        goal: String,
        generation: UInt64,
        prewarmGeneration: UInt64?,
        opCancel: PhoneOperationCancellation,
        initialScreen: PokiCore.ToolAnswer? = nil,
        initialCompletedActions: [String] = [],
        initialLaunchedApp: (bundleID: String, remainingGoal: String)? = nil,
        turnGoalIsSensitive: Bool = false,
        onEvent: @escaping @MainActor (FastVoiceActionEvent) -> Void
    ) async -> StreamingLoopResult {
        let buffer = TurnDiagnosticBuffer()
        let outcome = await runStreamingLoopBody(
            goal: goal,
            generation: generation,
            prewarmGeneration: prewarmGeneration,
            opCancel: opCancel,
            initialScreen: initialScreen,
            initialCompletedActions: initialCompletedActions,
            initialLaunchedApp: initialLaunchedApp,
            turnGoalIsSensitive: turnGoalIsSensitive,
            diagnosticBuffer: buffer,
            onEvent: onEvent
        )
        return StreamingLoopResult(
            outcome: outcome,
            actionTargets: buffer.targets,
            triggeredSafetyRefusal: buffer.triggeredSafetyRefusal
        )
    }

    private func runStreamingLoopBody(
        goal: String,
        generation: UInt64,
        prewarmGeneration: UInt64?,
        opCancel: PhoneOperationCancellation,
        initialScreen: PokiCore.ToolAnswer? = nil,
        initialCompletedActions: [String] = [],
        initialLaunchedApp: (bundleID: String, remainingGoal: String)? = nil,
        turnGoalIsSensitive: Bool = false,
        diagnosticBuffer: TurnDiagnosticBuffer,
        onEvent: @escaping @MainActor (FastVoiceActionEvent) -> Void
    ) async -> FastVoiceRunOutcome {
        guard let selection = resolveModelOverride?() ?? Self.resolveFastModel(in: storage) else {
            return .failed(VoiceError.noBridge.words)
        }

        let supportsImages = selection.model.input.contains(.image)
        var latestScreen: PokiCore.ToolAnswer
        if let initialScreen {
            latestScreen = initialScreen
        } else if let prewarmGeneration, let prewarmed = await consumePrewarmIfFresh(expectedGeneration: prewarmGeneration) {
            latestScreen = prewarmed
        } else {
            guard let initial = await invokeTool(
                "look",
                arguments: Self.lookArgs(supportsImages: supportsImages),
                generation: generation,
                opCancel: opCancel
            ) else {
                return .cancelled
            }
            latestScreen = initial
        }
        guard isCurrentRun(generation, opCancel: opCancel) else { return .cancelled }
        if let stop = terminalControlOutcome(from: latestScreen, generation: generation, opCancel: opCancel) {
            return stop
        }

        if latestScreen.isError { return .failed(VoiceDirect.scrubSecrets(latestScreen.text)) }

        var scrollCount = 0
        var completedActions = initialCompletedActions
        var turnNotes: [String] = []
        var needsScreenRefresh = false
        var activeLaunchedApp = initialLaunchedApp
        let priorTurnAppForContinuation = lastCompletedTurnApp
        let initialCalculatorValue = priorTurnAppForContinuation == "com.apple.calculator"
            ? FastVoiceSafetyGuard.calculatorDisplayValue(screenText: latestScreen.text, bundleID: latestScreen.readApp)
            : nil
        var previousTurnHadNoAction = false
        var roundNumber = 0
        while true {
            roundNumber += 1
            var logged = false
            @MainActor func record(_ kind: String, target: String = "none", location: String = "", reason: String = "none") {
                guard isCurrentRun(generation, opCancel: opCancel) else { return }
                logged = true
                decisionLog?("round=\(roundNumber) action=\(kind) target=\(target)\(location) reason=\(reason)")
            }
            guard isCurrentRun(generation, opCancel: opCancel) else { return .cancelled }

            if needsScreenRefresh {
                guard let refreshed = await invokeTool(
                    "look",
                    arguments: Self.lookArgs(supportsImages: supportsImages),
                    generation: generation,
                    opCancel: opCancel
                ) else {
                    return .cancelled
                }
                if let stop = terminalControlOutcome(from: refreshed, generation: generation, opCancel: opCancel) {
                    return stop
                }
                if refreshed.isError { return .failed(VoiceDirect.scrubSecrets(refreshed.text)) }
                latestScreen = refreshed
                needsScreenRefresh = false
            }

            let userMessage = buildTurnMessage(
                goal: goal,
                screen: latestScreen,
                completedActions: completedActions,
                scrollCount: scrollCount,
                turnNotes: turnNotes,
                launchedApp: activeLaunchedApp,
                priorTurnApp: priorTurnAppForContinuation,
                initialCalculatorValue: initialCalculatorValue,
                supportsImages: supportsImages
            )
            onModelInputBuilt?(Self.buildModelInputDiagnostic(
                round: roundNumber,
                screen: latestScreen,
                supportsImages: supportsImages
            ))
            turnNotes.removeAll()

            guard isCurrentRun(generation, opCancel: opCancel) else { return .cancelled }
            let cancelToken = CancellationToken()
            activeStreamCancel = cancelToken
            defer {
                if activeStreamCancel === cancelToken {
                    activeStreamCancel = nil
                }
            }

            let stream: AsyncStream<FastVoiceStreamEvent>
            do {
                stream = try await streamTurn(selection, Self.systemPrompt, [.user(userMessage)], cancelToken)
            } catch {
                record("none", reason: "stream_error")
                guard isCurrentRun(generation, opCancel: opCancel) else { return .cancelled }
                return .failed(VoiceDirect.scrubSecrets(error.localizedDescription))
            }
            guard isCurrentRun(generation, opCancel: opCancel) else {
                cancelToken.cancel()
                return .cancelled
            }

            // Producer-consumer concurrent streaming dispatch (inspired by walidboulanouar/freefall,
            // MIT License): the producer parses SSE deltas and enqueues each complete newline-delimited
            // action line immediately while the consumer executes lines FIFO without waiting for the
            // rest of the model reply.
            let (lineQueue, lineContinuation) = AsyncStream<QueuedStreamItem>.makeStream(bufferingPolicy: .unbounded)
            let producer = Task {
                var guardState = StreamTextGuard()
                var parser = SingleLineActionParser()
                var diverged = false
                for await event in stream {
                    if Task.isCancelled || cancelToken.isCancelled { break }
                    switch event {
                    case .textDelta(let delta):
                        let accepted = guardState.feed(delta)
                        if let reason = guardState.diverged {
                            diverged = true
                            lineContinuation.yield(.diverged(reason))
                            cancelToken.cancel()
                            break
                        }
                        for parsed in parser.feed(accepted) {
                            lineContinuation.yield(.line(parsed))
                        }
                    case .error(let message):
                        lineContinuation.yield(.error(message))
                        cancelToken.cancel()
                        break
                    case .done(let reason):
                        // Only flush an un-terminated trailing line when the stream ended cleanly (`.normal`).
                        // Truncated or aborted streams must never flush partial fragments such as `tap 1`.
                        if reason == .normal, !diverged, !cancelToken.isCancelled {
                            for parsed in parser.flush() {
                                lineContinuation.yield(.line(parsed))
                            }
                        }
                        lineContinuation.yield(.finished(reason))
                        break
                    }
                    if diverged || cancelToken.isCancelled { break }
                }
                lineContinuation.finish()
            }
            let unregister = cancelToken.onCancel {
                producer.cancel()
                lineContinuation.finish()
            }
            defer {
                cancelToken.cancel()
                unregister()
            }

            var turnExecutedActions = 0
            var previousActionWasTap = false
            var dispatchedSameScreen = false
            var sawDivergenceOrRejection = false
            var streamFinishReason: FastVoiceStreamFinishReason?
            var streamError: String?

            func stopStreamNow() {
                cancelToken.cancel()
            }

            for await event in lineQueue {
                guard isCurrentRun(generation, opCancel: opCancel) else {
                    stopStreamNow()
                    return .cancelled
                }
                switch event {
                case .diverged(let reason):
                    record("unknown", reason: "diverged")
                    sawDivergenceOrRejection = true
                    turnNotes.append("stream diverged: \(reason)")
                    stopStreamNow()

                case .error(let message):
                    record("none", reason: "stream_error")
                    streamError = message
                    stopStreamNow()

                case .finished(let reason):
                    streamFinishReason = reason
                    if reason != .normal { record("none", reason: reason == .truncated ? "truncated" : "aborted") }

                case .line(let parsed):
                    switch parsed {
                    case .done:
                        stopStreamNow()
                        record("done")
                        lastCompletedTurnApp = latestScreen.readApp
                        return dispatchedSameScreen ? .dispatched : .completed

                    case .rejected(let raw, let reason):
                        record("unknown", reason: "invalid_action")
                        sawDivergenceOrRejection = true
                        turnNotes.append("rejected '\(raw)': \(reason); output ONLY one valid line such as tap <ref>, tap @\"<exact_label>\", tap <x> <y>, or done")
                        stopStreamNow()

                    case .action(let raw, let doAction, let targetDescription):
                        let kind = ["launch", "tap", "key", "type", "button", "swipe", "scroll", "scroll_to", "back", "wait"]
                            .first { doAction[$0] != nil } ?? "unknown"
                        var target = doAction
                        var decision = "cancelled"
                        let decisionScreen = latestScreen
                        let decisionScreenWasStale = dispatchedSameScreen
                        defer {
                            var location = Self.decisionLocation(target, screen: decisionScreen)
                            if decision == "unmatched_target" {
                                let messages = ["消息", "訊息", "messages"].contains(targetDescription?.lowercased() ?? "")
                                location += messages ? " requested=messages" : " requested=label"
                            }
                            record(
                                kind,
                                target: Self.decisionTarget(target, screen: decisionScreen),
                                location: location,
                                reason: decision
                            )
                            diagnosticBuffer.append(Self.buildActionTargetDiagnostic(
                                round: roundNumber,
                                actionKind: kind,
                                action: target,
                                decisionScreen: decisionScreen,
                                isStaleDecisionScreen: decisionScreenWasStale,
                                isSensitiveTurnGoal: turnGoalIsSensitive,
                                reason: decision
                            ))
                        }
                        guard let resolvedAction = resolveTargetAction(
                            doAction, targetDescription: targetDescription, in: latestScreen.text
                        ) else {
                            decision = "unmatched_target"
                            stopStreamNow()
                            return .failed(AppLocalization.text("Poki couldn’t identify a single available button for this action."))
                        }
                        target = resolvedAction
                        let isWaitOnly = Self.isWaitOnlyAction(resolvedAction)
                        let isTyping = Self.isTypingAction(resolvedAction)
                        if !isWaitOnly {
                            onEvent(.stateChanged(isTyping: isTyping))
                        }
                        let useStreamContinue = Self.isSameScreenStreamable(resolvedAction)

                        // Dispatch one line per call to preserve per-step timing and cancellation.
                        var argFields: [String: JSON] = [
                            "actions": .array([resolvedAction]),
                            "light": .bool(false),
                            "picture": .bool(supportsImages && !useStreamContinue),
                        ]
                        if useStreamContinue {
                            argFields["stream_continue"] = .bool(true)
                        }
                        // A numbered type in this reply still refers to the screen shown before the tap.
                        if previousActionWasTap, resolvedAction["type"] != nil, resolvedAction["ref"]?.int != nil {
                            argFields["fast_voice_prior_tap"] = .bool(true)
                        }
                        let args = JSON.object(argFields).serialized()
                        guard let answer = await invokeTool(
                            "do",
                            arguments: args,
                            generation: generation,
                            opCancel: opCancel
                        ) else {
                            stopStreamNow()
                            return .cancelled
                        }

                        guard isCurrentRun(generation, opCancel: opCancel) else { return .cancelled }
                        decision = Self.decisionReason(answer)
                        if let stop = terminalControlOutcome(from: answer, generation: generation, opCancel: opCancel) {
                            stopStreamNow()
                            return stop
                        }

                        let lostRead = Self.lostReadAfterInput(answer)
                        if answer.isError && !lostRead {
                            stopStreamNow()
                            return Self.actionFailure(kind)
                        }

                        // Report the native input time before handling the resulting screen.
                        activeLaunchedApp = nil
                        previousActionWasTap = resolvedAction["tap"] != nil
                        turnExecutedActions += 1
                        if raw.lowercased().hasPrefix("scroll ") { scrollCount += 1 }
                        let recordedAction = FastVoiceDiagnosticSanitizer.formatCompletedAction(
                            raw: raw,
                            action: resolvedAction,
                            decisionScreenText: decisionScreen.text,
                            appBundleID: decisionScreen.readApp,
                            isSensitiveTurnGoal: turnGoalIsSensitive
                        )
                        completedActions.append(recordedAction)
                        if completedActions.count > 12 {
                            completedActions.removeFirst(completedActions.count - 12)
                        }
                        if !isWaitOnly, Self.hasConfirmedDeviceInput(answer) {
                            onEvent(.inputCommitted(isTyping: isTyping, completedAtUptime: answer.actionFinishedUptime))
                            guard isCurrentRun(generation, opCancel: opCancel) else { return .cancelled }
                        }

                        if lostRead {
                            stopStreamNow()
                            lastCompletedTurnApp = answer.readApp ?? latestScreen.readApp
                            return .dispatched
                        }

                        dispatchedSameScreen = useStreamContinue && answer.text.split(separator: "\n").contains {
                            $0.hasPrefix("stream_step: same_screen_dispatched") || $0.hasPrefix("stream_step: same_screen_confirmed")
                        }
                        needsScreenRefresh = dispatchedSameScreen
                        if !dispatchedSameScreen { latestScreen = answer }
                    }
                }
                if sawDivergenceOrRejection || streamError != nil || streamFinishReason != nil || cancelToken.isCancelled {
                    break
                }
            }

            stopStreamNow()

            guard isCurrentRun(generation, opCancel: opCancel) else { return .cancelled }
            if !logged { record("none", reason: "empty_response") }
            if streamFinishReason == .aborted { return .cancelled }
            if let streamError {
                return .failed(VoiceDirect.scrubSecrets(streamError))
            }
            if streamFinishReason == .truncated {
                turnNotes.append("previous response truncated before newline; reissue complete action line")
            }
            if turnExecutedActions == 0 && (turnNotes.isEmpty || previousTurnHadNoAction) {
                return Self.actionFailure("unknown")
            }
            previousTurnHadNoAction = turnExecutedActions == 0
        }
    }

    // MARK: - Helpers

    private func consumePrewarmIfFresh(expectedGeneration: UInt64) async -> PokiCore.ToolAnswer? {
        if let pending = prewarmTask {
            let generation = activeGeneration
            let result = await pending.value
            guard activeGeneration == generation else { return nil }
            if prewarmTask == pending {
                prewarmTask = nil
                prewarmOperationCancel = nil
            }
            if let result, result.generation == expectedGeneration {
                cachedPrewarm = result
            }
        }
        guard let cached = cachedPrewarm else { return nil }
        cachedPrewarm = nil
        guard cached.generation == expectedGeneration,
              uptime() - cached.timestamp <= prewarmTTL else {
            return nil
        }
        return cached.answer
    }

    private func terminalControlOutcome(
        from answer: PokiCore.ToolAnswer,
        generation: UInt64,
        opCancel: PhoneOperationCancellation
    ) -> FastVoiceRunOutcome? {
        guard isCurrentRun(generation, opCancel: opCancel) else { return .cancelled }
        if answer.automationAuthorizationDeclined { return .declined(answer.text) }
        if answer.waitingForOwner || answer.manualUnlockRequired { return .needsOwnerApproval(answer.text) }
        if answer.isError {
            let status = Self.toolStatusText(answer.text)
            if status.hasPrefix("cancelled:") { return .cancelled }
            if status.contains("owner declined") { return .declined(answer.text) }
        }
        return nil
    }

    private static func launchBundleID(in action: JSON) -> String? {
        guard let launch = action["launch"] else { return nil }
        return launch["bundle"]?.string ?? launch.string
    }

    private static func lostReadAfterInput(_ answer: PokiCore.ToolAnswer) -> Bool {
        answer.isError && answer.actionFinishedUptime != nil && answer.text.hasPrefix("read: failed")
            && !answer.text.contains("\nerror:")
    }

    private static func actionFailure(_ kind: String) -> FastVoiceRunOutcome {
        let reason = switch kind {
        case "type": AppLocalization.text("Poki couldn’t enter text.")
        case "key": AppLocalization.text("Poki couldn’t press the key.")
        case "tap": AppLocalization.text("Poki couldn’t tap the control.")
        case "launch": AppLocalization.text("Poki couldn’t open the app.")
        case "swipe", "scroll", "scroll_to": AppLocalization.text("Poki couldn’t scroll.")
        default: AppLocalization.text("Poki couldn’t complete the action.")
        }
        return .failed(reason)
    }

    private static func toolStatusText(_ text: String) -> String {
        text.lowercased().split(separator: "\n").filter { raw in
            let line = raw.drop(while: \.isWhitespace)
            guard let first = line.first, !first.isNumber, !"+~[".contains(first) else { return false }
            return !line.hasPrefix("gone since") && !line.hasPrefix("did: type ") && !line.hasPrefix("did: tap ")
        }.joined(separator: "\n")
    }

    private static func hasNotSentMarker(_ text: String) -> Bool {
        text.contains("not_sent") || text.contains("not sent") || text.contains("nothing was sent")
    }

    /// Distinguishes verified device input from `do` answers that returned without confirming any input
    /// (e.g. wait-only, blocked, or refused steps where PokiCore populates `actionFinishedAt` but leaves
    /// `actionFinishedUptime` nil). Test stubs that populate neither timestamp still pass through.
    private static func hasConfirmedDeviceInput(_ answer: PokiCore.ToolAnswer) -> Bool {
        if answer.actionFinishedUptime != nil { return true }
        return answer.actionFinishedAt == nil
    }

    static func isTypingAction(_ action: JSON) -> Bool {
        action["type"] != nil || action["key"] != nil
    }

    static func isWaitOnlyAction(_ action: JSON) -> Bool {
        guard case .object(let fields) = action, !fields.isEmpty else { return false }
        return fields.keys.allSatisfy { $0 == "wait" || $0 == "wait_until" }
    }

    private static func fastPathKindName(_ action: FastVoiceFastPath.Action) -> String {
        switch action {
        case .openApp: return "open_app"
        case .openSettingsPage: return "open_settings_page"
        case .goHome: return "go_home"
        case .back: return "back"
        case .scroll: return "scroll"
        }
    }

    static func isSameScreenStreamable(_ action: JSON) -> Bool {
        if let tap = action["tap"] {
            return tap.int != nil || tap["ref"]?.int != nil
        }
        if let key = action["key"]?.text?.lowercased() {
            return key != "return" && key != "enter"
        }
        return false
    }

    static func isPokiInFrontText(_ text: String) -> Bool {
        text.contains("poki: Poki is in front.")
    }

    private static let inlineReadTimestampRegex = try! NSRegularExpression(
        pattern: #"   read: \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2}) \(\d+ ms\)"#
    )

    static func formattedScreenText(for rawText: String) -> String {
        if isPokiInFrontText(rawText) {
            return """
            Poki is currently in front (do not tap Poki's own UI).
            Open the target app directly with `launch <app_name_or_bundle_id>` (for example `launch Calculator` or `launch com.apple.Preferences`). Do NOT press `button home` to open an app.
            """
        }
        // Strip per-read volatile timestamps embedded in Computer.swift's header line
        // (`app: <app>   read: <ISO8601> (<ms> ms)   screen: <w>x<h> pt[   note: ...]`) and the
        // repeated 1:1 pixel-point screenshot boilerplate (already stated once in `systemPrompt`),
        // while preserving `app:`, `screen:`, `note:`, unknown-size warnings, `Duo Split View`,
        // `did:`, `error:`, `read: failed`, `touch effect: unconfirmed`, and numbered element rows.
        let filtered: [String] = rawText
            .split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { rawSubsequence in
                let rawLine = String(rawSubsequence)
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("screenshot: "),
                   trimmed.contains(" px wide, 1 px = 1 screen point") {
                    return nil
                }
                if trimmed.hasPrefix("app: "),
                   let match = inlineReadTimestampRegex.firstMatch(
                       in: rawLine,
                       range: NSRange(rawLine.startIndex..., in: rawLine)
                   ),
                   let range = Range(match.range, in: rawLine) {
                    var updated = rawLine
                    updated.removeSubrange(range)
                    return updated
                }
                return rawLine
            }
        return filtered.joined(separator: "\n")
    }

    private static func buildModelInputDiagnostic(
        round: Int,
        screen: PokiCore.ToolAnswer,
        supportsImages: Bool
    ) -> ModelInputDiagnostic {
        let rows = FastVoiceSafetyGuard.parseScreenTextRows(in: screen.text)
        let omittedCount = parseOmittedElementCount(in: screen.text)
        let hasJPEG = screen.jpeg.map { !$0.isEmpty } ?? false
        let imageSent = supportsImages && hasJPEG
        let dims = imageSent ? FastVoicePrivateTurnDiagnosticLog.jpegDimensions(from: screen.jpeg) : nil
        let omittedReason: String? = {
            if imageSent { return nil }
            if !supportsImages { return "model_no_vision" }
            if screen.text.contains("picture: left out") { return "picture_false" }
            return "no_jpeg_available"
        }()
        return ModelInputDiagnostic(
            round: round,
            app: screen.readApp,
            imageSent: imageSent,
            imageWidth: dims?.width,
            imageHeight: dims?.height,
            imageQuality: imageSent ? screen.pictureQuality : nil,
            imageBytes: imageSent ? screen.jpeg?.count : nil,
            imageOmittedReason: omittedReason,
            listedElementCount: rows.count,
            omittedElementCount: omittedCount
        )
    }

    private static func parseOmittedElementCount(in screenText: String) -> Int {
        for rawLine in screenText.split(separator: "\n") {
            let line = String(rawLine)
            guard let range = line.range(of: #"…\s*(\d+)\s+more not listed"#, options: .regularExpression) else { continue }
            let digits = line[range].split { !$0.isNumber }.first
            if let digits, let n = Int(digits) { return n }
        }
        return 0
    }

    private static func requiresSensitiveDiagnosticRedaction(
        outcome: FastVoiceRunOutcome,
        goal: String,
        remainingGoal: String?
    ) -> Bool {
        if FastVoiceDiagnosticSanitizer.isSensitiveTurnGoal(goal: goal, remainingGoal: remainingGoal) {
            return true
        }
        switch outcome {
        case .declined, .needsOwnerApproval:
            return true
        case .completed, .dispatched, .failed, .cancelled:
            return false
        }
    }

    /// Resolves the actual action-time target control label strictly from `decisionScreen`
    /// (the screen read prior to execution), never guessing or backfilling from post-action reads.
    private static func buildActionTargetDiagnostic(
        round: Int,
        actionKind: String,
        action: JSON,
        decisionScreen: PokiCore.ToolAnswer,
        isStaleDecisionScreen: Bool,
        isSensitiveTurnGoal: Bool = false,
        reason: String
    ) -> ActionTargetDiagnostic {
        let rows = FastVoiceSafetyGuard.parseScreenTextRows(in: decisionScreen.text)
        let ref = action["tap"]?.int ?? action["tap"]?["ref"]?.int ?? action["ref"]?.int
        let rawCoord: (x: Double, y: Double)? = {
            if let arr = action["tap"]?.array, arr.count >= 2, let x = arr[0].double, let y = arr[1].double {
                return (x, y)
            }
            if case .object(let obj) = action["tap"], let x = obj["x"]?.double, let y = obj["y"]?.double {
                return (x, y)
            }
            return nil
        }()
        let isPasscodeOrSecure = rows.contains(where: \.isSecure)
        let isHighRiskScreen = isSensitiveTurnGoal
            || isPasscodeOrSecure
            || FastVoiceSafetyGuard.hasHighRiskPage(
                screenText: decisionScreen.text,
                bundleID: decisionScreen.readApp
            )

        var matchedRow: FastVoiceSafetyGuard.ScreenTextRow?
        var labelSource = "unavailable"
        var point: (x: Int, y: Int)? = rawCoord.map { (Int($0.x.rounded()), Int($0.y.rounded())) }

        if let ref {
            if let row = rows.first(where: { $0.ref == ref }) {
                matchedRow = row
                labelSource = row.label.isEmpty ? "ref_empty_label" : "ref_exact"
                if point == nil, let center = row.center {
                    point = (Int(center.x.rounded()), Int(center.y.rounded()))
                }
            } else {
                labelSource = "ref_missing"
            }
        } else if let coord = rawCoord {
            let screenSize = FastVoiceSafetyGuard.parseScreenSize(in: decisionScreen.text)
            let maxArea: Double = {
                guard let screenSize, screenSize.width > 0, screenSize.height > 0 else { return 250_000 }
                return screenSize.width * screenSize.height * 0.65
            }()
            let hit = rows
                .filter { row in
                    guard let frame = row.frame, !frame.isEmpty, frame.area <= maxArea else { return false }
                    return frame.contains(coord)
                }
                .min { ($0.frame?.area ?? .greatestFiniteMagnitude) < ($1.frame?.area ?? .greatestFiniteMagnitude) }
            if let hit {
                matchedRow = hit
                labelSource = hit.label.isEmpty ? "coord_empty_label" : "coord_hit"
            } else {
                labelSource = rows.isEmpty ? "no_screen_tree" : "coord_no_element"
            }
        } else {
            labelSource = "non_target_action"
        }

        return ActionTargetDiagnostic(
            round: round,
            app: decisionScreen.readApp,
            actionKind: actionKind,
            ref: ref,
            point: point,
            controlType: matchedRow?.type,
            rawLabel: isSensitiveTurnGoal ? nil : matchedRow?.label,
            labelSource: isSensitiveTurnGoal ? "redacted" : labelSource,
            isPasscodeOrSecureScreen: isPasscodeOrSecure,
            isHighRiskScreen: isHighRiskScreen,
            isStaleDecisionScreen: isStaleDecisionScreen,
            reason: reason,
            forceRedact: isSensitiveTurnGoal
        )
    }

    private func buildTurnMessage(
        goal: String,
        screen: PokiCore.ToolAnswer,
        completedActions: [String],
        scrollCount: Int,
        turnNotes: [String],
        launchedApp: (bundleID: String, remainingGoal: String)? = nil,
        priorTurnApp: String? = nil,
        initialCalculatorValue: Double? = nil,
        supportsImages: Bool
    ) -> UserMessage {
        var lines: [String] = ["Goal: \(goal)"]
        if let launchedApp {
            lines.append("Remaining task after launch (\(launchedApp.bundleID)): \(launchedApp.remainingGoal)")
        } else if let priorTurnApp,
                  let currentApp = screen.readApp,
                  priorTurnApp.caseInsensitiveCompare(currentApp) == .orderedSame {
            var continuationLine = "Continuation context: the previous turn already operated in \(currentApp); if the user continues from the current screen result, act directly on it and do NOT clear or reset first unless asked."
            if currentApp.lowercased() == "com.apple.calculator", let initialCalculatorValue {
                let startText = initialCalculatorValue.rounded() == initialCalculatorValue && abs(initialCalculatorValue) < 1e15
                    ? String(Int(initialCalculatorValue))
                    : String(initialCalculatorValue)
                continuationLine += " Turn started from displayed value \(startText); if Completed actions already entered the continuation, output done."
            }
            lines.append(continuationLine)
        }
        if scrollCount > 0 {
            lines.append("Scroll inputs so far: \(scrollCount) scrolls.")
        }
        if !completedActions.isEmpty {
            lines.append("Completed actions: \(completedActions.joined(separator: " -> "))")
        }
        if !turnNotes.isEmpty {
            lines.append("Notes: \(turnNotes.joined(separator: "; "))")
        }
        lines.append("Current screen:\n\(Self.formattedScreenText(for: screen.text))")
        let promptText = lines.joined(separator: "\n\n")
        if supportsImages, let jpeg = screen.jpeg, !jpeg.isEmpty {
            let blocks: [ContentBlock] = [
                .text(TextContent(text: promptText)),
                .image(ImageContent(data: jpeg.base64EncodedString(), mimeType: "image/jpeg")),
            ]
            return UserMessage(content: .blocks(blocks))
        }
        return UserMessage(content: .text(promptText))
    }

    /// Normalizes model-emitted `launch` lines to explicit `{bundle: ...}` so PokiCore passes
    /// canonical bundle IDs directly to the runner instead of failing when live `InstalledApps`
    /// cache is absent, and resolves `@"target"` lines conservatively by exact element text match.
    private func resolveTargetAction(
        _ action: JSON,
        targetDescription: String?,
        in screenText: String
    ) -> JSON? {
        if targetDescription == nil, case .object(var fields) = action, let rawLaunch = fields["launch"]?.string {
            let trimmed = rawLaunch.trimmingCharacters(in: .whitespacesAndNewlines)
            if let canonical = FastVoiceFastPath.resolveAppBundleID(trimmed) {
                fields["launch"] = .object(["bundle": .string(canonical)])
                return .object(fields)
            }
            if trimmed.contains("."), !trimmed.contains(" ") {
                fields["launch"] = .object(["bundle": .string(trimmed)])
                return .object(fields)
            }
            return action
        }
        guard let targetDescription else { return action }
        guard let ref = Self.findExactElementRef(matching: targetDescription, in: screenText) else {
            return nil
        }
        guard case .object(var fields) = action else { return nil }
        if fields["tap"] == .string("@") {
            fields["tap"] = .number(Double(ref))
            return .object(fields)
        }
        if fields["ref"] == .string("@") {
            fields["ref"] = .number(Double(ref))
            return .object(fields)
        }
        return nil
    }

    private static let interactiveRowTypes: Set<String> = [
        "Button", "Key", "Switch", "CheckBox", "Cell", "Link", "Tab",
        "MenuItem", "TextField", "SecureTextField", "SearchField", "TextView", "SegmentedControl", "Slider",
    ]

    /// Matches PokiCore's numbered element rows (` 12 Button "Send" (x, y)`, `+12 ...`, `~12 ...`)
    /// as well as bracketed `[12] Button "Send"` rows, returning the ref only on a unique exact match
    /// (preferring a unique interactive control when a static display label shares the same text).
    static func findExactElementRef(matching label: String, in screenText: String) -> Int? {
        let needle = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        let rows = FastVoiceSafetyGuard.parseScreenTextRows(in: screenText)
        let exactRows = rows.filter {
            $0.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == needle
        }
        if exactRows.count == 1 { return exactRows[0].ref }
        if exactRows.count > 1 {
            let interactive = exactRows.filter { interactiveRowTypes.contains($0.type) }
            return interactive.count == 1 ? interactive[0].ref : nil
        }
        let tabs = FastVoiceSafetyGuard.bottomTabs(in: screenText).filter { row in
            let text = row.label.lowercased()
            guard text.hasPrefix(needle) else { return false }
            let badge = String(text.dropFirst(needle.count))
            return badge.range(of: #"^(?:\s*=\s*|[,，、 ]\s*|[（(])\d+\+?(?:条未读消息|条未读|未读)?[）)]?$"#, options: .regularExpression) != nil
        }
        if !tabs.isEmpty { return tabs.count == 1 ? tabs[0].ref : nil }
        var matched: [(ref: Int, type: String)] = []
        for rawLine in screenText.split(separator: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            guard let (ref, rest) = parseNumberedElementRow(trimmed) else { continue }
            if rest.trimmingCharacters(in: .whitespaces).lowercased() == needle {
                let typeToken = rest.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                matched.append((ref, typeToken))
            }
        }
        if matched.count == 1 { return matched[0].ref }
        let interactive = matched.filter { interactiveRowTypes.contains($0.type) }
        return interactive.count == 1 ? interactive[0].ref : nil
    }

    private static func parseNumberedElementRow(_ trimmed: String) -> (ref: Int, rest: String)? {
        if trimmed.hasPrefix("["),
           let closeBracket = trimmed.firstIndex(of: "]"),
           let ref = Int(trimmed[trimmed.index(after: trimmed.startIndex)..<closeBracket]),
           ref > 0 {
            let rest = String(trimmed[trimmed.index(after: closeBracket)...])
            return (ref, rest)
        }
        var index = trimmed.startIndex
        if trimmed[index] == "+" || trimmed[index] == "~" {
            index = trimmed.index(after: index)
        }
        let digitStart = index
        while index < trimmed.endIndex, trimmed[index].isASCII, trimmed[index].isNumber {
            index = trimmed.index(after: index)
        }
        guard index > digitStart,
              index < trimmed.endIndex,
              trimmed[index] == " ",
              let ref = Int(trimmed[digitStart..<index]),
              ref > 0 else {
            return nil
        }
        let rest = String(trimmed[trimmed.index(after: index)...])
        return (ref, rest)
    }

    // MARK: - Live PiSwiftAI Streaming Adapter

    /// Builds the provider HTTP transport for Fast Voice, mounting `ChatGPTAccount.ResponsesClient`
    /// across both SIWC (`openai`) and Codex (`openai-codex`) ChatGPT sign-in paths so 401 handling,
    /// safe retries, and error redaction stay consistent.
    nonisolated static func httpClient(
        for provider: ModelProvider,
        model: PiSwiftAI.Model,
        sessionID: String,
        env: [String: String]? = nil
    ) -> (any ProviderHTTPClient)? {
        var client: (any ProviderHTTPClient)?
        if provider == .custom {
            client = CustomEndpointClient(for: model, sessionID: sessionID)
        }
        if provider.signsIn {
            client = ChatGPTAccount.ResponsesClient(
                transport: DefaultProviderHTTPClient(env: env)
            )
        }
        if model.api == .googleGenerativeAI {
            client = GeminiRetryTransport(
                underlying: client ?? DefaultProviderHTTPClient(env: env)
            )
        }
        return client
    }

    private static func liveStreamTurn(
        selection: FastVoiceModelSelection,
        systemPrompt: String,
        messages: [PiSwiftAI.Message],
        sessionID: String,
        credentialCache: SessionCredentialCache? = nil,
        cancel: CancellationToken,
        storage: PokiStorage
    ) async throws -> AsyncStream<FastVoiceStreamEvent> {
        let provider = selection.provider
        let model = selection.model
        let apiKey: String?
        if !provider.signsIn, let cached = credentialCache?.key(for: provider, piProvider: model.provider) {
            apiKey = cached
        } else if provider == .custom {
            let custom = CustomProviders.provider(piProvider: model.provider, storage: storage)
                ?? CustomProviders.current(in: storage)
            apiKey = custom.flatMap { CustomProviders.key($0.id, storage: storage) } ?? "none"
            if let apiKey, !apiKey.isEmpty {
                credentialCache?.store(apiKey, for: provider, piProvider: model.provider)
            }
        } else {
            apiKey = await ModelCredential.apiKey(
                for: provider,
                piProvider: model.provider,
                codexService: storage.codexService,
                codexHome: storage.codexHome,
                modelKeysService: storage.keychainService
            )
            guard !cancel.isCancelled else { throw CancellationError() }
            if !provider.signsIn, let apiKey, !apiKey.isEmpty {
                credentialCache?.store(apiKey, for: provider, piProvider: model.provider)
            }
        }
        guard let apiKey, !apiKey.isEmpty else {
            throw VoiceError.noBridge
        }

        var options = SimpleStreamOptions()
        options.apiKey = apiKey
        options.reasoning = selection.apiReasoning
        options.maxTokens = 160
        options.maxRetries = 1
        options.timeoutMs = 20_000
        options.signal = cancel
        options.sessionId = PiLoop.sessionCacheKey(for: provider, model: model, sessionID: sessionID)
        options.headers = openCodeSessionHeaders(model: model, sessionId: sessionID, headers: options.headers)
        if provider == .custom {
            options.identity = PiLoop.clientIdentity()
        }
        options.httpClient = Self.httpClient(
            for: provider,
            model: model,
            sessionID: sessionID,
            env: options.env
        )
        if model.api == .googleGenerativeAI {
            let googleOpts = PiLoop.RequestOptions(
                thinkingLevel: selection.thinkingLevel,
                maxToolResultImages: 1,
                googleMediaResolution: .low,
                includeThoughts: false
            )
            options.onPayload = { payload in
                PiLoop.applyGoogleRequestOptions(payload, options: googleOpts)
            }
        }

        let context = Context(systemPrompt: systemPrompt, messages: messages)
        options = Self.fastStreamOptions(
            options,
            provider: provider,
            model: model,
            thinkingLevel: selection.thinkingLevel,
            sessionID: sessionID
        )
        let diagnosticClient = LocalModelDiagnosticHTTPClient(
            flow: "fast_voice",
            provider: provider.rawValue,
            model: model.id,
            apiKey: apiKey,
            storage: storage,
            underlying: options.httpClient ?? DefaultProviderHTTPClient(env: options.env)
        )
        options.httpClient = diagnosticClient
        let started = ProcessInfo.processInfo.systemUptime
        AppLog.shared.add("voice", "fast model start")
        let eventStream: AssistantMessageEventStream
        if model.api == .googleGenerativeAI {
            eventStream = try streamGeminiWithRetry(model: model, context: context, options: options)
        } else {
            eventStream = try streamSimple(model: model, context: context, options: options)
        }

        return AsyncStream { continuation in
            let completed = LockedState(false)
            let reader = Task {
                var sawThinking = false
                var sawText = false
                defer {
                    let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                    AppLog.shared.add("voice", "fast model total_ms=\(ms)")
                }
                for await event in eventStream {
                    if Task.isCancelled || cancel.isCancelled { break }
                    switch event {
                    case .thinkingDelta(_, let delta, _) where !delta.isEmpty && !sawThinking:
                        sawThinking = true
                        AppLog.shared.add("voice", "fast model reasoning received")
                    case .textDelta(_, let delta, _):
                        if !delta.isEmpty {
                            if !sawText {
                                sawText = true
                                let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                                AppLog.shared.add("voice", "fast model first_text_ms=\(ms)")
                            }
                            continuation.yield(.textDelta(delta))
                        }
                    case .error(_, let message):
                        completed.withLock { $0 = true }
                        let errorText = message.errorMessage ?? "Fast Voice model error"
                        diagnosticClient.recordFallbackModelError(errorText)
                        continuation.yield(.error(errorText))
                        continuation.finish()
                        return
                    case .done(let reason, _):
                        completed.withLock { $0 = true }
                        let mapped: FastVoiceStreamFinishReason = switch reason {
                        case .stop: .normal
                        case .aborted: .aborted
                        case .length, .toolUse, .pending, .error, .deferred: .truncated
                        }
                        continuation.yield(.done(mapped))
                        continuation.finish()
                        return
                    default:
                        break
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                let finished = completed.withLock { $0 }
                if !finished {
                    cancel.cancel()
                }
                reader.cancel()
            }
        }
    }
}
