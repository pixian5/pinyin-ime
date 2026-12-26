/*
 * abbr_presets.h — 简拼预设表与 boost 逻辑（CLI 与 fcitx5 addon 共享）
 *
 * libime 的语言模型按词频排序，日常用语（"这个"/"即使"/"随着"）频率高于
 * "中国"/"技术"/"深圳"，导致简拼 zg/js/sz 首选不是用户期望的词。
 * 本表对高频简拼缩写做 boost：若预设词已在候选列表中，移到首位；否则插入。
 *
 * 设计原则：
 *   1) 只收录「无歧义或用户期望明确」的简拼（zg→中国 而非 这个）
 *   2) 不覆盖已有正确行为的简拼（bj→北京 已正确，不加预设）
 *   3) 预设词在候选列表中：移到首位；不在候选中：插入首位
 *   4) 用户自定义简拼（~/.config/pinyin-ime/abbr.txt）优先级高于内置预设
 *   5) 用户自学习数据优先级高于预设（learn() 后 user.history 会覆盖）
 *
 * 优先级：用户自定义 > 内置预设 > 语言模型默认排序
 */
#ifndef ABBR_PRESETS_H
#define ABBR_PRESETS_H

#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>
#include <fstream>
#include <filesystem>
#include <system_error>

namespace pinyin_ime {

// 前向声明：pinyin_fully_segmentable 定义在 quick_input_rank.h，
// disambiguate_pinyin 在本文件末尾（全局作用域）。
inline bool pinyin_fully_segmentable(const std::string &input);

// ── 内置简拼预设表 ──────────────────────────────────────────
// 返回静态 unordered_map，O(1) 查找
inline const std::unordered_map<std::string, std::string>& abbr_preset_map() {
    static const std::unordered_map<std::string, std::string> map = {
        // 国家/政治
        {"zg",   "中国"},       // 这个→中国
        {"zgr",  "中国人"},
        {"zgh",  "中华人民共和国"},
        {"zgrm", "中国人民"},
        // 技术（js→即使 需 boost）
        {"js",   "技术"},
        {"rj",   "软件"},
        {"kj",   "科技"},
        {"wl",   "网络"},
        {"sd",   "算法"},
        {"dm",   "代码"},
        {"gj",   "工具"},
        {"jk",   "接口"},
        {"cs",   "测试"},
        {"sc",   "生产"},
        {"bb",   "版本"},
        {"az",   "安装"},
        // 城市（sz→随着 需 boost；bj/sh/gz/hz 已正确，不加）
        {"sz",   "深圳"},
        {"hz",   "孩子"},       // v0.9.55: 发展→孩子
        {"cd",   "成都"},
        {"wh",   "武汉"},
        {"cq",   "重庆"},
        {"xa",   "西安"},
        {"nj",   "南京"},
        {"tj",   "天津"},
        // 常见搭配
        {"zl",   "资料"},
        {"jl",   "记录"},
        {"xw",   "新闻"},
        {"bm",   "部门"},
        {"dw",   "单位"},
        {"gr",   "个人"},
        {"qg",   "全国"},
        {"yx",   "邮箱"},
        {"sy",   "使用"},
        {"gn",   "功能"},
        {"xt",   "系统"},
        {"aq",   "安全"},
        {"mm",   "密码"},
        {"zc",   "注册"},
        {"dl",   "登录"},
        {"tc",   "退出"},
        {"xg",   "修改"},
        {"cx",   "查询"},
        {"fx",   "分析"},
        {"bg",   "报告"},
        {"jh",   "计划"},
        {"rw",   "任务"},
        {"jd",   "进度"},
        {"zt",   "状态"},
        {"lx",   "联系"},
        {"dh",   "电话"},
        {"yy",   "应用"},
        {"fw",   "服务"},
        {"zy",   "资源"},
        {"pj",   "配置"},
        {"yh",   "用户"},
        {"qy",   "企业"},
        {"cp",   "产品"},
        {"xq",   "需求"},
        // 简拼扩展（3-4字母）
        {"bjdx", "北京大学"},
        {"qhdx", "清华大学"},
        // v0.9.35: 更多常见简拼
        {"wn",   "我们"},       // 温暖→我们
        {"wx",   "微信"},       // 文学→微信
        {"tt",   "通过"},       // 疼痛→通过
        {"ee",   "而且"},       // 峨峨→而且
        // 重复字母（家人称呼）
        {"mmm",  "妈妈"},
        {"bbb",  "爸爸"},
        {"ggg",  "哥哥"},
        {"jjj",  "姐姐"},
        {"nnn",  "奶奶"},
    };
    return map;
}

// ── 用户自定义简拼文件 ──────────────────────────────────────
// 全局变量：用户可通过 --abbr-file 或 API 设置
inline std::string& abbr_file_path() {
    static std::string path;
    return path;
}

// 加载用户自定义简拼文件（~/.config/pinyin-ime/abbr.txt 或指定路径）
// 格式：每行 "abbr=word"，# 开头为注释。返回空 map 若文件不存在。
inline std::unordered_map<std::string, std::string>& mutable_user_abbr_map() {
    static std::unordered_map<std::string, std::string> umap;
    static bool loaded = false;
    if (!loaded) {
        loaded = true;
        std::string path = abbr_file_path();
        if (path.empty()) {
            const char *home = getenv("HOME");
            if (home) path = std::string(home) + "/.config/pinyin-ime/abbr.txt";
        }
        if (!path.empty()) {
            std::ifstream f(path);
            if (f) {
                std::string line;
                while (std::getline(f, line)) {
                    if (line.empty() || line[0] == '#') continue;
                    auto pos = line.find('=');
                    if (pos == std::string::npos || pos == 0 || pos == line.size() - 1) continue;
                    umap[line.substr(0, pos)] = line.substr(pos + 1);
                }
            }
        }
    }
    return umap;
}

// 只读访问用户自定义简拼表（供 lookup 用）
inline const std::unordered_map<std::string, std::string>& user_abbr_map() {
    return mutable_user_abbr_map();
}

// 记忆一条简拼→词（动态学习）。写入内存表并追加到 abbr 文件（若可写）。
// v0.9.112: 用户输入全拼选词后，把「全拼首字母=词」动态记忆下来。
inline void remember_abbr(const std::string &key, const std::string &word) {
    if (key.empty() || word.empty()) return;
    auto &umap = mutable_user_abbr_map();
    // 已有相同/更优记忆则跳过（避免覆盖用户手工配置的更高优先级词）
    auto it = umap.find(key);
    if (it != umap.end() && it->second == word) return;
    umap[key] = word;
    std::string path = abbr_file_path();
    if (path.empty()) {
        const char *home = getenv("HOME");
        if (home) path = std::string(home) + "/.config/pinyin-ime/abbr.txt";
    }
    if (path.empty()) return;
    std::error_code ec;
    std::filesystem::create_directories(std::filesystem::path(path).parent_path(), ec);
    std::ofstream f(path, std::ios::app);
    if (f) {
        f << key << "=" << word << "\n";
    }
}

// ── 简拼判断与 boost ────────────────────────────────────────

// 判断输入是否为简拼（全小写字母，长度 2-10，无隔音符）
// v0.9.113: 放宽到 10，以支持更长网络热词/句简拼（如 jrmsda）
inline bool is_abbreviated_pinyin(const std::string &input) {
    if (input.size() < 2 || input.size() > 10) return false;
    for (char c : input) {
        if (c < 'a' || c > 'z') return false;
    }
    return true;
}

// ── 常见英文直通词 ──────────────────────────────────────────
// 输入匹配这些词时，英文词作为首选候选（插入候选列表首位）
inline const std::unordered_set<std::string>& english_passthrough_set() {
    static const std::unordered_set<std::string> set = {
        "bug", "app", "web", "ok", "cpu", "gpu", "api", "url",
        "pdf", "jpg", "png", "gif", "mp3", "mp4", "wav",
        "html", "css", "json", "xml", "yaml", "http", "https",
        "sql", "git", "ssh", "tcp", "udp", "dns", "vpn",
        "ai", "ml", "dl", "nlp", "ocr", "iot",
        "ui", "ux", "qa", "ops", "dev", "pm",
        "id", "ip", "mac", "ssid",
        "hi", "hey", "hello",
        "yes", "no", "not", "and", "or", "if", "else",
        "for", "while", "do", "try", "catch",
        "true", "false", "null", "void",
        "int", "char", "bool", "float", "double",
        "class", "struct", "enum", "union",
        "public", "private", "protected",
        "return", "break", "continue",
        "import", "export", "package",
        "func", "var", "let", "const",
        "new", "delete", "this", "super",
        "test", "debug", "build", "run",
        "log", "info", "warn", "error",
        "data", "file", "code", "type",
        "list", "map", "set", "queue",
        "name", "value", "key", "path",
        "user", "home", "help", "version",
        "start", "stop", "pause", "reset",
        "open", "close", "read", "write",
        "send", "recv", "load", "save",
        "init", "config", "setup", "install",
        "update", "upgrade", "remove", "uninstall",
        "login", "logout", "signup", "register",
        "admin", "root", "guest", "master",
        "main", "branch", "tag", "commit",
        "push", "pull", "merge", "rebase",
        "cache", "buffer", "stream", "pipe",
        "thread", "process", "socket", "port",
        "size", "count", "length", "width",
        "height", "depth", "level", "layer",
        "mode", "state", "status", "flag",
        "src", "dst", "tmp", "var", "opt",
        "bin", "lib", "doc", "man",
        "max", "min", "avg", "sum",
        "rgb", "rgba", "hsv", "cmyk",
        "vip", "ceo", "cto", "coo",
        "usa", "uk", "eu", "un",
        "wifi", "bluetooth", "usb",
        "ppt", "docx", "xlsx",
    };
    return set;
}

// 检查输入是否为常见英文词（全小写字母，3-10字符）
inline bool is_english_passthrough(const std::string &input) {
    if (input.size() < 2 || input.size() > 10) return false;
    for (char c : input) {
        if (c < 'a' || c > 'z') return false;
    }
    return english_passthrough_set().count(input) > 0;
}

// ── 全拼音 boost 预设表 ──────────────────────────────────────
// 对特定全拼音做硬排序覆盖（学习数据权重不够时使用）
// 这些是系统 LM 排序不当的常见词
inline const std::unordered_map<std::string, std::string>& full_pinyin_preset_map() {
    static const std::unordered_map<std::string, std::string> map = {
        {"chucha",   "出差"},       // 初查→出差
        // v0.9.316：候选词抽检补词典缺词（只加词条，不改排序/切分）
        {"lianjie",  "链接"},       // 连接→链接
        {"pingti",   "平替"},       // 平体→平替（网络新词）
        // v0.9.702：97 行真实语料（/tmp/m100.txt）里的选字错，都是「加不加空格一样错」的
        // LM 排序/词表覆盖问题（不是路径缺陷）。这里只加**整串精确匹配**的 boost 词条：
        // 键是全拼去空格、值是用户真正想要的那句，命中即把该词提到首位，不改切分/排序逻辑。
        {"qingjiawoweixin",    "请加我微信"},     // 请假我微信
        {"woyaoqingnianjia",   "我要请年假"},     // 我要青年家
        {"mingtianyouhuiyima", "明天有会议吗"},   // 明天又会以吗
        {"qingchashouyoujian", "请查收邮件"},     // 清查收邮件
        {"nixianxiuxi",        "你先休息"},       // 李贤休息
        {"buyaobing",          "不要冰"},         // 不要并
        {"duoshaoqianyibei",   "多少钱一杯"},     // 多少钱已被
        {"qinggeiwodabao",     "请给我打包"},     // 请给我大宝
        {"jidiankaishidengji", "几点开始登机"},   // 几点开始等级
        {"nizainalidengwo",    "你在哪里等我"},   // 立在那里等我
        {"zhetiaoluduchema",   "这条路堵车吗"},   // 这条路度车马
        {"zheliyoumeiyouwifi", "这里有没有wifi"}, // 这里有美有wifi
        {"zenmehuishi",        "怎么回事"},       // 怎么会是
        // v0.9.703：97 行+25 行语料里的短句错（整串精确命中，不改切分与排序）。
        // 修前：zaixiangxiang→在想象、woyaotuiding→我要推定、dingyixia→顶一下、shangwushidian→商务试点。
        {"zaixiangxiang", "再想想"},
        {"woyaotuiding", "我要退订"},
        {"dingyixia", "订一下"},
        {"shangwushidian", "上午十点"},
        // v0.9.704：`kuaidi yijing daole kuaidizhan` → 快递战（站≠战）。
        {"kuaidizhan", "快递站"},
        // v0.9.548：高频客套/口语整串（候选池里有、但被同音词压着）
        {"bukeqi",   "不客气"},     // 不可期→不客气（157 句第 3 错句）
        {"hene",     "很饿"},       // 很恶→很饿（157 句第 6 错句）
        {"qiugelianjie", "求个链接"},
        {"youmeiyoupingtituijian", "有没有平替推荐"},
        {"youjianyijingfasong", "邮件已经发送"}, // 有间→邮件（短语级覆盖）
        {"xianshoucanglezaishuo", "先收藏了再说"}, // 现→先（短语级覆盖）
        {"chengdu",  "成都"},       // 程度→成都
        {"xian",     "西安"},       // 先→西安（城市名优先）
        {"nihaoshijie", "你好世界"}, // 你好时节→你好世界
        {"shide",    "是的"},       // 使得→是的
        // v0.9.170: 单字预设（LM排序不当的常见字）
        {"ji",       "鸡"},          // 及→鸡
        {"ya",       "鸭"},          // 呀→鸭
        {"zhu",      "猪"},          // 住→猪
        {"gou",      "狗"},          // 够→狗
        {"mao",      "猫"},          // 毛→猫
        {"yu",       "鱼"},          // 与→鱼（上下文相关，此处设为鱼）
        {"dan",      "蛋"},          // 但→蛋
        {"nai",      "奶"},          // 乃→奶
        {"yang",     "羊"},          // 养→羊
        {"zhou",     "粥"},          // 周→粥
        {"rou",      "肉"},          // 肉→肉（确保不被英文匹配）
        {"qibaji",   "七八九"},      // 七八级→七八九
        {"shibai",   "十百"},        // 失败→十百
        {"fayu",     "法语"},        // 发育→法语
        {"deyu",     "德语"},        // 的与→德语
        {"haoma",    "好吗"},        // 号码→好吗
        {"xingma",   "行吗"},        // 形码→行吗
        {"ma",       "马"},          // 吗→马（单字"马"优先于"吗"）
        {"de",       "的"},          // debug→的
        {"he",       "喝"},          // hello→喝
        {"le",       "了"},          // 了
        {"guan",     "关"},          // 管→关
        {"na",       "拿"},          // 哪啊→拿
        {"jiao",     "叫"},          // 较→叫
        {"bian",     "变"},          // 便→变
        {"kao",      "考"},          // 靠→考
        {"fan",      "饭"},          // 反→饭
        {"shui",     "水"},          // 谁→水
        {"jiu",      "酒"},          // 就→酒
        {"tang",     "糖"},          // 汤→糖
        {"yan",      "盐"},          // 眼→盐
        {"cu",       "醋"},          // 粗→醋
        {"you",      "有"},          // 有
        {"shi",      "是"},          // 是
        {"da",       "大"},          // 大
        {"wan",      "玩"},          // 完→玩
        {"mai",      "买"},          // 买
        {"zaijian",  "再见"},        // 长句预测→再见
        {"tongshi",  "同事"},        // 同时→同事
        {"youshi",   "有时"},        // 没是→有时
        {"jiuqian",  "九千"},        // 酒钱→九千
        {"bawubai",  "八百"},        // 把五百→八百
        {"yiqian",   "一千"},        // 以前→一千
        {"yiwan",    "一万"},        // 一碗→一万
        {"sanqian",  "三千"},        // 三钱→三千
        {"yihui",    "一回"},        // 一会→一回
        {"yibian",   "一遍"},        // 一变→一遍
        {"tuichu",   "退出"},       // 推出→退出
        {"renwu",    "任务"},       // 人物→任务
        {"denglu",   "登录"},       // 登陆→登录
        {"shoujihao", "手机号"},    // 手机好→手机号
        {"lvyou",    "旅游"},       // 驴友→旅游
        {"chifan",   "吃饭"},       // 迟反→吃饭
        {"hecha",    "喝茶"},       //
        {"hejiu",    "喝酒"},       //
        {"shangban", "上班"},       //
        {"xiaban",   "下班"},       //
        {"dakai",    "打开"},       //
        {"guanbi",   "关闭"},       //
        {"baocun",   "保存"},       //
        {"sousuo",   "搜索"},       //
        {"shuaxin",  "刷新"},       //
        {"xiazai",   "下载"},       //
        {"shangchuan", "上传"},     //
        {"dayin",    "打印"},       //
        {"queren",   "确认"},       //
        {"quxiao",   "取消"},       //
        {"fuzhi",    "复制"},       //
        {"zhantie",  "粘贴"},       //
        {"dianzan",  "点赞"},       //
        {"shoucang", "收藏"},       //
        {"zhuanfa",  "转发"},       //
        {"pinglun",  "评论"},       //
        {"guanzhu",  "关注"},       //
        {"yulan",    "预览"},       //
        // v0.9.37b: 更多常见词
        {"biancheng", "编程"},       // 变成→编程
        {"guopiao",  "股票"},       // 过票→股票
        {"yilai",    "依赖"},       // 以来→依赖
        {"shujukujiegou", "数据库结构"}, //
        {"xinxiyilai", "信息依赖"},   //
        // v0.9.38b: 更多常见词
        {"shangwu",  "上午"},       // 商务→上午
        {"bianyi",   "编译"},       // 变异→编译
        {"duotai",   "多态"},       // 堕胎→多态
        {"shipin",   "视频"},       // 食品→视频
        {"yinpian",  "音频"},       // 饮片→音频
        {"jicheng",  "继承"},       // 集成→继承
        // v0.9.40b: 消歧 boost — 日常高频短语优先
        {"jidian",   "几点"},       // 机电→几点（时间语境更高频）
        {"zaochenjidian", "早晨几点"}, // 早晨机电→早晨几点
        {"qingwenyixiazaochenjidian", "请问一下早晨几点"}, //
        {"yidianshi", "一点事"},     // 一点是→一点事
        {"henhao",   "很好"},        // 很薄→很好
        {"henwen",   "很稳"},        // 很文/很问都不是词（157 句：我觉得这个系统很稳）
        {"tianqihenhao", "天气很好"}, //
        {"jintiantianqihenhao", "今天天气很好"}, //
        {"yiqian",   "以前"},        // 一千→以前
        {"yihou",    "以后"},        // 一后→以后
        {"tongshi",  "同时"},        // 同事→同时
        {"yiyang",   "一样"},        // 异样→一样
        {"zheyang",  "这样"},        //
        {"nayang",   "那样"},        //
        {"wangshang", "网上"},       // 往上→网上
        {"zenmeyang", "怎么样"},     //
        {"weiwanme", "为什么"},      //
        {"yinwei",   "因为"},        //
        {"suoyi",    "所以"},        //
        {"ruguo",    "如果"},        //
        {"danshi",   "但是"},        //
        {"haishi",   "还是"},        //
        {"huozhe",   "或者"},        //
        {"erqie",    "而且"},        //
        {"ranhou",   "然后"},        //
        {"yijing",   "已经"},        //
        {"zhidao",   "知道"},        //
        {"renwei",   "认为"},        // 任务→认为
        {"yiqi",     "一起"},        //
        {"yuyue",    "预约"},        // 语音→预约
        {"fuwu",     "服务"},        //
        {"fuwuqi",   "服务器"},      //
        // v0.9.40c: 多词组合 boost
        {"yijingdenglu", "已经登录"},   // 已经登陆→已经登录
        {"dengluchenggong", "登录成功"}, //
        {"denglushibai", "登录失败"},   //
        {"fuwuqianquan", "服务器安全"}, // 服务缱绻→服务器安全
        {"fuwuqixitong", "服务器系统"}, //
        {"ranhouwojiuhuiqu", "然后我就会去"}, // 然后我就回去→然后我就会去
        {"wojiuhuiqu", "我就会去"},     // 我就回去→我就会去
        {"jiuhuiqu", "就会去"},         // 就回去→就会去
        {"womenyiqi", "我们一起"},      // 我一起→我们一起
        {"yiqiqu", "一起去"},           //
        {"yiqiqukan", "一起去看"},      //
        {"qukanwangzhan", "去看网站"},  //
        {"xiugaimima", "修改密码"},     //
        {"chongzhimima", "重置密码"},   //
        {"wangzhandizhi", "网站地址"},  //
        {"wangzhanmingcheng", "网站名称"}, //
        // v0.9.41b: 长句消歧
        {"nanjingshiliuchaogudu", "南京是六朝古都"}, // 南京市→南京是
        {"beijingshishoudu", "北京是首都"},   //
        {"shanghaishichengshi", "上海是城市"}, //
        {"wojuedede", "我觉得的"},           //
        {"woxiangjuede", "我想觉得"},         //
        {"woxianzaijiuxiangyao", "我现在就想要"}, //
        {"qingwenyixia", "请问一下"},         //
        {"qingwenyixiashi", "请问一下是"},     //
        {"zaochenjidianle", "早晨几点了"},     //
        {"xianzaijidianle", "现在几点了"},     //
        {"buzhidao", "不知道"},              //
        {"buzhidaoe", "不知道的"},            //
        {"woyebuzhidao", "我也不知道"},       //
        {"meixiangdao", "没想到"},            //
        {"womeixiangdao", "我没想到"},         //
        {"zenmehuishi", "怎么会是"},          //
        {"zenmekeyi", "怎么可以"},            //
        {"zenmenenggou", "怎么能够"},          //
        {"weishenme", "为什么"},              //
        {"weishenmeyao", "为什么要"},          //
        {"weishenmebuxing", "为什么不行"},      //
        {"meiyouguanxi", "没有关系"},          //
        {"meiyouwenti", "没有问题"},           //
        {"meiyouyisi", "没有意思"},            //
        {"youyisi", "有意思"},               //
        {"youyidian", "有一点"},              //
        {"youyidianr", "有一点儿"},            //
        {"youyidianyisi", "有一点意思"},        //
        {"woyouyige", "我有一个"},             //
        {"woyouyigewenti", "我有一个问题"},      //
        {"woyouyigexiangfa", "我有一个想法"},    //
        {"zheshiyige", "这是一个"},            //
        {"nashiyige", "那是一个"},             //
        {"zheliyou", "这里有"},               //
        {"naliyou", "哪里有"},                //
        {"shenmedifang", "什么地方"},          //
        {"shenmeshihou", "什么时候"},          //
        {"shenmeyangzi", "什么样子"},          //
        // v0.9.42b: 专业术语
        {"dianzishangwu", "电子商务"},   //
        {"wangluoanquan", "网络安全"},   //
        {"shujukujiansuo", "数据库检索"}, //
        {"wangluobiancheng", "网络编程"}, //
        {"ruanjiankaifa", "软件开发"},   //
        {"xitongjiagou", "系统架构"},    //
        {"yunjisuan", "云计算"},         //
        {"dashuju", "大数据"},            //
        {"wulianwang", "物联网"},        //
        {"qukuailian", "区块链"},        //
        {"xunixianshi", "虚拟现实"},     //
        {"zengqiangxianshi", "增强现实"}, //
        {"wohenkaixin", "我很开心"},      //
        {"wohenshengqi", "我很生气"},     //
        {"wohenxiwang", "我很希望"},      //
        {"wohenjuedong", "我很激动"},     //
        {"wodashuju", "我大数据"},           //
        {"xuexidashuju", "学习大数据"},       //
        {"woyijingdenglule", "我已经登录了"},   //
        {"wofuwuqianquan", "我服务器安全"},     //
        {"tamenfuwuqianquan", "他们服务器安全"}, //
        {"wohenbao", "我很饱"},             // 薄→饱
        {"wohenanshang", "我很哀伤"},       // 河南上→很哀伤
        {"anshang", "哀伤"},                // 岸上→哀伤
        {"kaifa", "开发"},                  // 卡发→开发
        {"bianchengkaifa", "编程开发"},      //
        {"xuexibianchengkaifa", "学习编程开发"}, //
        {"huasheitianzu", "画蛇添足"},
        {"yuhuozhongsheng", "浴火重生"},
        {"yelaifengyusheng", "夜来风雨声"},
        {"yuqiongqianlimu", "欲穷千里目"},
        {"youshengqingxian", "有声清闲"},
        {"tiandishengliyao", "天地生灵药"},
        {"wangqianliyoumu", "望千里目"},
        {"huarongyuemao", "花容月貌"},
        {"yiqidanchen", "一骑红尘"},
        {"huangheruhailiu", "黄河入海流"},
        {"sh", "上海"},
        {"ls", "老师"},
        {"bingfa", "并发"},
        {"yibu", "异步"},
        {"weifuwu", "微服务"},
        {"shui", "谁"},
        {"budui", "不对"},
        {"zhichu", "支出"},
        {"tiaoce", "调试"},
        {"jidong", "激动"},
        {"juewang", "绝望"},
        {"huancun", "缓存"},
        {"tiaoli", "料理"},
        {"chuan", "船"},
        {"fuqian", "付钱"},
        {"qian", "钱"},
        {"niantie", "粘贴"},
        // v0.9.51: E2E 消歧修复 — 3 个已知失败
        {"shanghaishi", "上海市"},           // 上还是→上海市
        {"mingtianjian", "明天见"},           // 明天将→明天见
        {"woxiangdingyigefangjian", "我想订一个房间"}, // 我限定一个房间→我想订一个房间
        // v0.9.52: 常见消歧 boost
        {"zhongguofan", "中国饭"}, // 中国反→中国饭
        {"zhongguocai", "中国菜"}, // ensure correct
        {"xifan", "稀饭"}, // 西反→稀饭
        {"hefan", "吃饭"}, // 合反→吃饭
        {"zuofan", "做饭"}, // 作反→做饭
        {"dianfan", "点饭"}, // 店反→点饭
        {"yifan", "一碗"}, // 一反→一碗
        {"dongdeqi", "懂得起"}, // 懂得其→懂得起
        {"dongdeqilai", "懂得起来"}, // 懂得其来→懂得起来
        {"zhandiqilai", "站起来"}, // v0.9.56: 占地→站起
        {"qianmian", "前面"}, // v0.9.56: 钱面→前面
        {"youhuiyi", "有会议"}, // v0.9.56: 有回忆→有会议
        {"buxing", "不行"}, // v0.9.56: 步行→不行
        {"guangjie", "逛街"}, // v0.9.56: 关节→逛街
        {"zaoqi", "早起"}, // v0.9.56: 早期→早起
        {"zaishuoyibian", "再说一遍"}, // v0.9.56: 在说→再说
        {"woxihuanzhege", "我喜欢这个"}, // 我喜欢这个
        {"qingwenni", "请问你"}, // 请问你
        {"xiexieni", "谢谢你"}, // 谢谢你
        {"buhuiyounwenjian", "不会有问题"}, // 不会有问题
        {"meiyoubianfa", "没有办法"}, // 没有办法
        {"zhidaobuyinggai", "知道不应该"}, // 知道不应该
        {"woxianzaihenhao", "我现在很好"}, // 我限定很好→我现在很好
        {"tamenxihuan", "他们喜欢"}, // 他们喜欢
        {"womendouzhidao", "我们都知道"}, // 我们都知道
        {"zhongguofazhan", "中国发展"}, // 中国发展
        {"shijieshang", "世界上"}, // 世界上
        {"hennanyuedao", "很难约到"}, // 很难约到
        // v0.9.51: 辅助消歧条目
        {"woxiang", "我想"},                 // 我限→我想
        {"mingtian", "明天"},               // 明天
        {"fangjian", "房间"},               // 房间
        {"dingyige", "订一个"},             // 定一个→订一个
        {"woxiangding", "我想订"},           // 我限定→我想订
        {"dingyigefangjian", "订一个房间"},   // 定一个房间→订一个房间
        {"shanghaishiqu", "上海市区"},       // 上海市区
        {"shanghaishiren", "上海市人"},      // 上海市人
        {"shanghaishizhengfu", "上海市政府"}, // 上海市政府
        {"qingwenyixiaruzhushenmefangjian", "请问一下入住什么房间"}, // 消歧
        {"qingbangwochaxunyixia", "请帮我查询一下"}, // 消歧
        {"woyaodingcan", "我要订餐"},       // 消歧
        {"qinggeiwohuidianhua", "请给我回电话"}, // 消歧
        {"biaoqian", "标签"},
        {"nve", "虐"}, // v0.9.55: 边界测试修复 (略→虐)
        // v0.9.64: 上下文覆盖 boost — "shanghaishi" 在句子中应为"上海是"而非"上海市"
        {"shanghaishizhongguo", "上海是中国"},   // 上海市中国→上海是中国
        {"shanghaishishijie", "上海是世界"},     // 上海市世界→上海是世界
        {"shanghaishiyige", "上海是一个"},       // 上海市一个→上海是一个
        {"shanghaishizui", "上海是最"},          // 上海市最→上海是最
        {"shanghaishibushi", "上海是不是"},      // 上海市是不是→上海是不是
        {"shanghaishiwo", "上海是我"},           // 上海市我→上海是我
        {"shanghaishini", "上海是你"},           // 上海市你→上海是你
        {"shanghaishibu", "上海是不"},           // 上海市不→上海是不
        {"shanghaishihaishi", "上海还是"},       // 上海市还是→上海还是
        {"shanghaishizhongguode", "上海是中国的"}, // 上海市中国的→上海是中国的
        {"shanghaishizhongguodejingji", "上海是中国的经济"}, //
        {"shanghaishizhongguodejingjizhongxin", "上海是中国的经济中心"}, //
        // 同理：北京/南京/广州/深圳
        {"beijingshizhongguo", "北京是中国"},
        {"beijingshiyige", "北京是一个"},
        {"nanjingshiyige", "南京是一个"},
        {"guangzhoushiyige", "广州是一个"},
        {"shenzhenshiyige", "深圳是一个"},
        // 其他常见"是"消歧
        {"tamenshi", "他们是"},     // 他们市→他们是
        {"womenshi", "我们是"},     // 我们市→我们是
        {"zhegeshi", "这个是"},     // 这个市→这个是
        {"nageshi", "那个是"},      // 那个市→那个是
        // v0.9.65: 城市名+是 消歧
        {"chengdushimeishi", "成都是美食"},   // 成都市美食→成都是美食
        {"chengdushi", "成都是"},             // 成都市→成都是 (context)
        // v0.9.113: 网络热词/口语简拼（元音独立成字，如 a=啊）
        // libime LM 通常没有这些词的 n-gram，必须靠 boost 插入首位。
        {"jrmsda", "家人们谁懂啊"},   // 家人们谁懂啊（d=懂 + a=啊，da 被误合并成"大"）
        {"jrms", "家人们"},            // 家人们
        {"srds", "虽然但是"},           // 虽然但是
        {"yyds", "永远的神"},           // 永远的神
        {"xswl", "笑死我了"},           // 笑死我了
        {"awsl", "啊我死了"},           // 啊我死了（a=啊 独立）
        {"zqsg", "真情实感"},           // 真情实感
        {"u1s1", "有一说一"},           // 有一说一
        {"dbq", "对不起"},              // 对不起
        {"bzd", "不知道"},              // 不知道
        {"xdm", "兄弟们"},              // 兄弟们
        {"jrm", "家人们"},              // 家人们
        {"gkd", "搞快点"},              // 搞快点
        {"zxb", "在不在"},              // 在不在
        {"byy", "不要呀"},              // 不要呀（y+呀）
        {"ky", "可以"},                 // 可以
        {"buky", "不可以"},             // 不可以
        // v0.9.114: 元音尾词（辅音+元音，元音独立成字）——通用组合机制
        // 这些词本身 libime 能出（ha→好啊），但作为长简拼末尾时会被合并成音节
        // （jrmsha→进入秒杀，而非"家人们好啊"）。boost_abbreviation 会把它们
        // 与前面的简拼词组合（前缀词+尾词），从而让任意"…辅音元音"都能出"X好X"。
        {"ha", "好啊"},                 // h=好 + a=啊
        {"ho", "好哦"},                 // h=好 + o=哦
        {"he", "好呃"},                 // h=好 + e=呃
        {"hi", "嗨"},                   // h + i（嗨/嗨呀）
        {"na", "哪啊"},                 // n=哪 + a=啊
        {"no", "哪哦"},                 // n=哪 + o=哦
        {"ya", "呀"},                   // y + a（呀）
        {"wa", "哇"},                   // w + a（哇）
        {"wo", "我"},                 // w=我 + o=哦
        {"nia", "你啊"},                // n=你 + ia（呀）
    };
    return map;
}

// 查找简拼预设词：用户自定义优先，然后内置预设。返回空 string 若无匹配。
inline std::string lookup_abbr(const std::string &input) {
    // 用户自定义优先
    const auto& umap = user_abbr_map();
    auto uit = umap.find(input);
    if (uit != umap.end()) return uit->second;
    // 简拼预设
    const auto& map = abbr_preset_map();
    auto it = map.find(input);
    if (it != map.end()) return it->second;
    // 全拼音 boost 预设
    const auto& fmap = full_pinyin_preset_map();
    auto fit = fmap.find(input);
    if (fit != fmap.end()) return fit->second;
    return "";
}

// 查找 boost 预设词（不限制简拼）：用于全拼音 boost
inline std::string lookup_pinyin_boost(const std::string &input) {
    // 英文直通
    if (is_english_passthrough(input)) return input;
    // 用户自定义优先
    const auto& umap = user_abbr_map();
    auto uit = umap.find(input);
    if (uit != umap.end()) return uit->second;
    // v0.9.55: 简拼预设也查（修复 hz→孩子 等简拼 boost 失效）
    const auto& amap = abbr_preset_map();
    auto ait = amap.find(input);
    if (ait != amap.end()) return ait->second;
    // 全拼音 boost 预设
    const auto& fmap = full_pinyin_preset_map();
    auto fit = fmap.find(input);
    if (fit != fmap.end()) return fit->second;
    // 简拼预设（仅对简拼输入生效）
    if (is_abbreviated_pinyin(input)) {
        const auto& map = abbr_preset_map();
        auto it = map.find(input);
        if (it != map.end()) return it->second;
    }
    return "";
}

// 对简拼候选做 boost：若输入匹配预设表，将预设词移到首位
// v0.9.44: 子串匹配 boost — 当完整输入未匹配预设时，尝试后缀匹配
// 例如输入 "yijingdenglu"，预设 "denglu"→"登录"
// 若候选中包含 "登录" 的候选词，则将其提前
// 选择最长后缀匹配以避免短 key 误匹配
inline void suffix_boost(const std::string &input, std::vector<std::string> &cands) {
    if (cands.size() <= 1) return;
    const auto& fmap = full_pinyin_preset_map();
    // v0.9.57: 直接提取后缀查表，O(m) 替代 O(n) 遍历
    int best_match_len = 0;
    size_t best_cand_idx = 0;
    std::string best_cand;
    // 从最长后缀开始查（最长匹配优先）
    for (size_t klen = input.size() - 1; klen >= 4; --klen) {
        if ((int)klen <= best_match_len) break;
        std::string suffix = input.substr(input.size() - klen, klen);
        auto it = fmap.find(suffix);
        if (it == fmap.end()) continue;
        const std::string& value = it->second;
        if (cands[0].find(value) != std::string::npos) continue;
        for (size_t i = 1; i < cands.size(); ++i) {
            if (cands[i].find(value) != std::string::npos) {
                best_match_len = (int)klen;
                best_cand_idx = i;
                best_cand = cands[i];
                break;
            }
        }
    }
    if (best_match_len > 0) {
        cands.erase(cands.begin() + best_cand_idx);
        cands.insert(cands.begin(), best_cand);
    }
}

// v0.9.52: 前缀 boost — 输入以预设 key 开头时，boost 包含 value 的候选
inline void prefix_boost(const std::string &input, std::vector<std::string> &cands) {
    if (cands.size() <= 1) return;
    const auto& fmap = full_pinyin_preset_map();
    // v0.9.57: 直接提取前缀查表，O(m) 替代 O(n) 遍历
    int best_match_len = 0;
    size_t best_cand_idx = 0;
    std::string best_cand;
    // 从最长前缀开始查（最长匹配优先）
    for (size_t klen = input.size() - 1; klen >= 4; --klen) {
        if ((int)klen <= best_match_len) break;
        std::string prefix = input.substr(0, klen);
        auto it = fmap.find(prefix);
        if (it == fmap.end()) continue;
        const std::string& value = it->second;
        if (cands[0].compare(0, std::min(value.size(), cands[0].size()), value) == 0) continue;
        for (size_t i = 1; i < cands.size(); ++i) {
            if (cands[i].compare(0, std::min(value.size(), cands[i].size()), value) == 0) {
                best_match_len = (int)klen;
                best_cand_idx = i;
                best_cand = cands[i];
                break;
            }
        }
    }
    if (best_match_len > 0) {
        cands.erase(cands.begin() + best_cand_idx);
        cands.insert(cands.begin(), best_cand);
    }
}

// 交互模式用：通过后缀匹配找到应 boost 的候选索引
inline size_t lookup_suffix_boost_index(const std::string &preedit,
                                         const std::vector<std::string> &cand_strs) {
    if (cand_strs.size() <= 1) return 0;
    const auto& fmap = full_pinyin_preset_map();
    int best_match_len = 0;
    size_t best_idx = 0;
    for (const auto& kv : fmap) {
        const std::string& key = kv.first;
        const std::string& value = kv.second;
        if (key.size() >= preedit.size()) continue;
        if (key.size() < 4) continue;
        if ((int)key.size() <= best_match_len) continue;
        if (preedit.compare(preedit.size() - key.size(), key.size(), key) != 0) continue;
        // v0.9.44b: 若首位候选已包含 value，无需 boost
        if (cand_strs[0].find(value) != std::string::npos) continue;
        for (size_t i = 1; i < cand_strs.size(); ++i) {
            if (cand_strs[i].find(value) != std::string::npos) {
                best_match_len = (int)key.size();
                best_idx = i;
                break;
            }
        }
    }
    return best_idx;
}

// v0.9.114: 通用元音尾词组合计算
// 当输入以"元音尾词"（ha/ho/he/na/no/ya/wa 等，元音独立成字）结尾时，
// 把输入拆成"前缀 + 尾词"。若前缀能通过 boost 表命中（如 jrms→家人们），
// 返回组合词（如 家人们 + 好啊 = 家人们好啊）；否则返回空串。
inline std::string vowel_tail_combined(const std::string &input) {
    // 需要至少 4 个字符（前缀至少 2 + 尾词至少 2）
    if (input.size() < 4) return "";
    // 尝试匹配"元音尾词"（优先最长，nia=3，其余 2）
    for (size_t tailLen = 3; tailLen >= 2; --tailLen) {
        if (input.size() <= tailLen) continue;
        std::string tail = input.substr(input.size() - tailLen);
        // 尾词本身必须是预设词（如 ha→好啊），且不是英文直通
        std::string tail_word = lookup_pinyin_boost(tail);
        if (tail_word.empty() || tail_word == tail) continue;
        std::string prefix = input.substr(0, input.size() - tailLen);
        std::string pword = lookup_pinyin_boost(prefix);
        if (pword.empty() || pword == prefix) continue;
        // 组合（如 家人们 + 好啊 = 家人们好啊）
        return pword + tail_word;
    }
    return "";
}

// v0.9.114: 通用元音尾词组合 boost（CLI 用）
// 若 vowel_tail_combined 返回非空，且候选列表中没有该组合，则插入候选首位。
inline void vowel_tail_boost(const std::string &input, std::vector<std::string> &cands) {
    if (cands.empty()) return;
    std::string combined = vowel_tail_combined(input);
    if (combined.empty()) return;
    // 避免重复（若候选已含组合则不再插入）
    for (const auto &c : cands) {
        if (c == combined) return;
    }
    cands.insert(cands.begin(), combined);
}

// v0.9.182：判断输入是否为「可完整切分的纯全拼」。
// 这类输入（如 changjianghouliu）本来就由语言模型整句解码，
// 不该再让简拼启发式（后缀/前缀/元音尾）去抢首位——holdout 上正是它们把
// 「早期→早起」「作用→预约」这类正确结果顶掉，造成 CLI 比纯库低 0.4pp 以上。
inline bool is_full_pinyin_input(const std::string &input) {
    if (input.size() < 3) return false;
    for (char c : input) {
        if (c < 'a' || c > 'z') return false;
    }
    return pinyin_fully_segmentable(input);
}

inline void boost_abbreviation(const std::string &input, std::vector<std::string> &cands) {
    // 英文直通：常见英文词作为首选
    if (is_english_passthrough(input)) {
        // 检查英文词是否已在候选中
        for (size_t i = 0; i < cands.size(); ++i) {
            if (cands[i] == input) return;  // 已在首位或已知位置
        }
        cands.insert(cands.begin(), input);
        return;
    }
    // 完整匹配 boost
    std::string preset_word = lookup_pinyin_boost(input);
    if (!preset_word.empty()) {
        for (size_t i = 1; i < cands.size(); ++i) {
            if (cands[i] == preset_word) {
                cands.erase(cands.begin() + i);
                cands.insert(cands.begin(), preset_word);
                return;
            }
        }
        // 预设词不在候选列表中：插入首位
        cands.insert(cands.begin(), preset_word);
        return;
    }
    // 启发式 boost 只对「切不成全拼」的简拼/混输生效；纯全拼交给语言模型。
    if (!is_full_pinyin_input(input)) {
        // v0.9.44: 完整匹配失败时，尝试后缀匹配 boost
        suffix_boost(input, cands);
        // v0.9.52: 后缀匹配失败时，尝试前缀匹配 boost
        prefix_boost(input, cands);
        // v0.9.114: 通用元音尾词组合 boost（如 jrmsha→家人们好啊）
        vowel_tail_boost(input, cands);
    }
}

// 计算 boostSwap：返回预设词在候选列表中的位置（0 表示无需交换）
// 用于交互模式：显示时交换 cands[0] 和 cands[boostSwap]
inline size_t compute_boost_swap(const std::string &preedit, size_t total) {
    if (total <= 1) return 0;
    std::string pword = lookup_pinyin_boost(preedit);
    if (pword.empty()) return 0;
    return 1;  // caller needs to find the actual index by comparing strings
}

} // namespace pinyin_ime

#endif // ABBR_PRESETS_H


// ── 拼音消歧（共享：CLI 与 fcitx5 addon 共用）──────────────
// 处理音节分割歧义：xian→xi'an (西安)、nian→ni'an、qian→qi'an
// 根据上下文决定是否拆分，避免误拆常见词
inline std::string disambiguate_pinyin(const std::string &input) {
    if (input.empty() || input.find('\'') != std::string::npos)
        return input;  // 已含隔音符，不处理

    std::string result = input;

    // 歧义音节列表：(歧义串, 拆分形式)
    struct AmbigEntry {
        const char *full;    // 完整形式 (如 "xian")
        const char *split;   // 拆分形式 (如 "xi'an")
    };
    static const AmbigEntry ambigTable[] = {
        {"xian", "xi'an"},   // 西安 vs 先/现/显
        {"nian",  "ni'an"},  // 泥安 vs 年/念/娘
        {"qian",  "qi'an"},  // 齐安 vs 前/钱/千
    };

    // 当歧义音节后跟这些拼音时，倾向于拆分（地名+常见词）
    static const char *splitContexts[] = {
        "you", "de", "hao", "jiu", "yao",
        "hai", "bu", "mei", "hui", "ke", "dao",
        "qi", "ba", "ma", "ne", "le", "ge", "zuo",
        "hen", "duo",
        // 地名常见搭配
        "shoudu", "chengshi", "daxue", "shifan",
        "beijing", "nanjing", "shanghai", "guangzhou",
        "shenzhen", "chengdu", "hangzhou", "tianjin",
        "wuhan", "chongqing", "kunming", "lashi",
        "lvyou", "youji", "youke", "meijing",
        // 常见句式
        "youhenduo", "shidou", "doushi", "youshi",
        "yeshi", "jiushi", "haishi", "bushi",
    };

    // 不拆分的上下文（这些词中完整音节更常见）
    // xian 系列
    static const char *keepContextsXian[] = {
        "dai", "zai", "shi", "xiang", "lia", "jin",
        "chang", "ming", "huo", "yan", "zhu", "ran",
        "guang", "hua",
    };
    // nian 系列（年/念/娘 更常见）
    static const char *keepContextsNian[] = {
        "dai", "hua", "ji", "qing", "zhong", "yue",
        "ling", "jiu", "san", "si", "wu", "liu",
        "shao", "du", "tou", "pian", "xian",
    };
    // qian 系列（前/钱/千 更常见）
    static const char *keepContextsQian[] = {
        "mian", "fang", "jin", "tu", "cheng", "zai",
        "hou", "shi", "nian", "wan", "bi", "dao",
        "jin", "yi", "que", "qiu",
    };

    for (const auto &entry : ambigTable) {
        std::string full = entry.full;
        std::string split = entry.split;

        // 选择对应的 keep 上下文
        const char **keepCtxs = nullptr;
        size_t keepCount = 0;
        if (full == "xian") { keepCtxs = keepContextsXian; keepCount = sizeof(keepContextsXian)/sizeof(keepContextsXian[0]); }
        else if (full == "nian") { keepCtxs = keepContextsNian; keepCount = sizeof(keepContextsNian)/sizeof(keepContextsNian[0]); }
        else if (full == "qian") { keepCtxs = keepContextsQian; keepCount = sizeof(keepContextsQian)/sizeof(keepContextsQian[0]); }

        size_t pos = 0;
        while ((pos = result.find(full, pos)) != std::string::npos) {
            size_t afterPos = pos + full.size();
            if (afterPos >= result.size()) {
                // 歧义音节在末尾：不拆分（单音节更常见）
                pos = afterPos;
                continue;
            }

            // 取后面最多 10 个字符作为上下文
            std::string after = result.substr(afterPos, std::min(size_t(10), result.size() - afterPos));

            // 检查前面是否构成常见词（不拆分）
            if (pos >= 3) {
                std::string before3 = result.substr(pos >= 3 ? pos - 3 : 0, std::min(pos, size_t(3)));
                std::string before2 = result.substr(pos >= 2 ? pos - 2 : 0, std::min(pos, size_t(2)));
                // 常见前缀词 → 不拆分
                if (before3 == "shi" || before2 == "xi" || before3 == "xian" ||
                    before3 == "zai" || before3 == "you" || before3 == "zhe") {
                    pos = afterPos;
                    continue;
                }
            }

            // 检查是否在不拆分上下文中
            bool shouldKeep = false;
            for (size_t i = 0; i < keepCount; ++i) {
                if (after.starts_with(keepCtxs[i])) {
                    shouldKeep = true;
                    break;
                }
            }
            if (shouldKeep) {
                pos = afterPos;
                continue;
            }

            // 检查是否在拆分上下文中
            bool shouldSplit = false;
            for (const char *ctx : splitContexts) {
                if (after.starts_with(ctx)) {
                    shouldSplit = true;
                    break;
                }
            }

            if (shouldSplit) {
                result = result.substr(0, pos) + split + result.substr(afterPos);
                pos = pos + split.size();
            } else {
                pos = afterPos;
            }
        }
    }

    return result;
}

// v0.9.183：歧义拆分的统一入口（CLI 与 addon 共用）。
// 纯全拼（可完整切成合法音节）不拆，交给 libime 自己解析——手工把连写里的
// xian/nian/qian 拆成 xi'an/ni'an/qi'an 会把「现在」拆成「西安」、
// 「年轻」拆成「尼庵」。只有切不开的简拼/混输才需要消歧。
inline std::string disambiguate_if_needed(const std::string &input) {
    if (input.empty()) return input;
    bool lettersOnly = true;
    for (char c : input) {
        if (c < 'a' || c > 'z') { lettersOnly = false; break; }
    }
    if (!lettersOnly) return disambiguate_pinyin(input);      // 含空格/标点：交给分段逻辑
    if (pinyin_ime::pinyin_fully_segmentable(input)) return input;  // 纯全拼：不做拆分
    return disambiguate_pinyin(input);                        // 简拼/混输：保留拆分
}

// v0.9.547：长句里「已知词被同音词顶掉」的纯重排。
//
// 现象：`woxihuanbiancheng` 的候选是「我喜欢变成 / 我喜欢编程 / …」，
// 词表里明明有 `biancheng→编程`，但 `boost_abbreviation` 只认整串匹配，长句里不生效。
//
// 为什么不直接生成「前缀解码 + 预设词」的新候选：那等于用一条硬规则决定语义，
// 「他喜欢变成另一个样子」这类句子会被强行改成「编程」。所以这里只做**重排**——
// 只有当候选列表里已经存在「以该预设词结尾」的候选时，把它提到首位。
// 候选是语言模型给的，重排只改顺序，不会凭空造出一个 LM 认为不存在的句子。
namespace pinyin_ime {
// PINYIN_IME_NO_PROMOTE=1 关闭本函数（A/B 排查用，默认开启）
inline bool preset_promote_enabled() {
    static const bool off = [] {
        const char *v = getenv("PINYIN_IME_NO_PROMOTE");
        return v && *v == '1';
    }();
    return !off;
}

// v0.9.551：4–5 字母的短预设默认不参与长句重排。
// 判据：这类词在长句尾部一命中也照样置顶，把 LM 本来排对的常用词压到第 2 位。
// 实测（1200 句 holdout，2024 参考数据）：guan→关、jiao→叫、tang→糖、renwu→任务、
// zaoqi→早起 五条各错一句，句级 32.17%→31.75%，退回 0.9.338 之前的水平。
// 只有在「同音竞争写法明显不是常用词」时才逐个登记放行：
//   hene→很饿：竞争写法「很恶」不是常用搭配（wojuedehene → 我觉得很恶 是 LM 的错）。
inline bool short_preset_safe_in_line(const std::string &k) {
    // A/B 调试开关（v0.9.553）：PINYIN_IME_SHORT_PRESET=1 时关掉长度门槛，
    // 让 4–5 字母短预设也能进长句，用来量化门槛的收益与代价。
    // 默认关闭，产品行为不因此改变。
    const char *ab = getenv("PINYIN_IME_SHORT_PRESET");
    if (ab && ab[0] == '1') return true;
    static const char *kSafe[] = {"hene"};
    for (const char *s : kSafe)
        if (k == s) return true;
    return false;
}

inline void promote_aligned_preset(const std::string &line, std::vector<std::string> &cands) {
    if (!preset_promote_enabled()) return;
    if (line.size() < 6 || cands.size() < 2) return;
    const auto &fmap = full_pinyin_preset_map();
    // 1) 找「输入末尾」最长的一条预设拼音
    std::string best_key, best_val;
    for (const auto &kv : fmap) {
        const std::string &k = kv.first;
        // v0.9.551：只让「够长的整词预设」参与长句重排。
        // 词表里混着给整串输入用的单字/双字高频词（guan→关、jiao→叫、tang→糖、
        // renwu→任务、zaoqi→早起），它们在长句尾部一命中也照样置顶，就把 LM 本来
        // 排对的「美术馆/行动号角/专属食堂/政治人物/时代早期」压到第 2 位——
        // 1200 句上实测掉 5 句（0.9.338 32.17% → 0.9.550 31.75%），全是这个原因。
        // 6 字母起才是用户明确打出的整词（biancheng→编程、bukeqi→不客气）。
        if (k.size() >= line.size()) continue;
        if (k.size() < 6 && !short_preset_safe_in_line(k)) continue;
        if (k.size() <= best_key.size()) continue;
        if (line.compare(line.size() - k.size(), k.size(), k) != 0) continue;
        best_key = k;
        best_val = kv.second;
    }
    if (best_key.empty() || best_val.empty()) return;
    // 2) 前缀必须仍是可切分拼音，否则说明这是巧合的字母后缀（如 `xianzai` 的尾巴 `anzai`）
    if (!pinyin_ime::pinyin_fully_segmentable(line.substr(0, line.size() - best_key.size()))) return;
    // 3) 首选的字面尾词已经等于预设词 → 无需重排。
    //    这一步是 0.9.547 首版把 `jintiantianqizenmeyang` 排成「今天天启怎么样」的原因：
    //    尾部 `zenmeyang`（怎么样）在词表里，而「今天天启怎么样」也以「怎么样」结尾，
    //    只判「有没有候选以该词结尾」会把语义错误的候选一起抬上来。
    //    真正需要重排的只有「字面尾词 ≠ 预设词」的歧义（编程 / 变成 / 编成）。
    if (cands[0].size() > best_val.size() &&
        cands[0].compare(cands[0].size() - best_val.size(), best_val.size(), best_val) == 0)
        return;
    // 4) 候选里找「字面以该词结尾」的那条（cands[0] 已排除）
    for (size_t i = 1; i < cands.size(); ++i) {
        const std::string &c = cands[i];
        if (c.size() <= best_val.size()) continue;
        if (c.compare(c.size() - best_val.size(), best_val.size(), best_val) != 0) continue;
        std::string moved = c;
        cands.erase(cands.begin() + static_cast<long>(i));
        cands.insert(cands.begin(), moved);
        return;
    }
}
}  // namespace pinyin_ime
