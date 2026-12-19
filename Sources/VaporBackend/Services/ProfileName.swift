import Foundation
import Vapor

/// Defines the reserved names and language rules for public profiles.
enum ProfileName {
    private static let reserved: Set<String> = [
        "admin", "administrator", "artist", "moderator", "radiance", "radiance support",
        "radiance team", "support", "unknown artist"
    ]

    /// Checks a proposed profile name before it is saved.
    ///
    /// - Parameter name: The display name supplied for the profile.
    /// - Returns: The supplied name with its original spelling and formatting.
    /// - Throws: HTTP 400 if the name is blank, reserved, or contains blocked language.
    @discardableResult
    static func validate(_ name: String) throws -> String {
        let normalized = String(name.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })
        let key = normalized.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let words = key.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else {
            throw Abort(.badRequest, reason: "Name is required")
        }
        guard !reserved.contains(words.joined(separator: " ")) else {
            throw Abort(.badRequest, reason: "This profile name is reserved. Choose a different name.")
        }
        let wordsSplitAtCapitals = separatingCapitalizedWords(in: normalized)
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        guard !containsBlockedTerm(in: key), !containsBlockedTerm(in: wordsSplitAtCapitals) else {
            throw Abort(.badRequest, reason: "This profile name contains inappropriate language. Choose a different name.")
        }
        return name
    }

    private static let maxPhraseLength = blocked.map { $0.split(separator: " ").count }.max() ?? 1

    private static let substitutions: [Character: Character] = [
        "0": "o", "1": "i", "3": "e", "4": "a", "5": "s", "7": "t", "@": "a", "$": "s", "!": "i", "|": "i"
    ]

    /// Ordinary words almost never contain these terms, so they are blocked inside longer words too.
    /// The exceptions are the words listed in ``ProfileName.embeddedExceptions``.
    private static let embeddedTerms = ["cocksuck", "faggot", "fuck", "nigga", "nigger"]
    private static let embeddedExceptions = ["niggard", "snigger"]

    /// Surname prefixes that stay attached to the capitalized word after them, as in McCoy or VanDyke.
    private static let namePrefixes: Set<String> = ["da", "de", "del", "di", "du", "la", "le", "mac", "mc", "o", "st", "van", "von"]

    private static func containsBlockedTerm(in name: String) -> Bool {
        if name.unicodeScalars.contains("\u{1F595}") { return true }
        let folded = name.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        return spellings(of: folded).contains(where: matches)
    }

    /// Undoes digits and symbols standing for letters, and letters stretched into long runs.
    private static func spellings(of name: String) -> Set<String> {
        let substituted = String(name.map { substitutions[$0] ?? $0 })
        var spellings: Set<String> = []
        for text in [name, substituted] {
            spellings.formUnion([text, shorteningRuns(in: text, to: 1), shorteningRuns(in: text, to: 2)])
        }
        return spellings
    }

    /// Shortens runs of three or more identical letters, so "fuuuuck" can match "fuck" and "asssss" can match "ass".
    private static func shorteningRuns(in text: String, to length: Int) -> String {
        var result = ""
        var run: (letter: Character, count: Int)?
        func flush() {
            guard let run else { return }
            result += String(repeating: run.letter, count: run.count >= 3 ? length : run.count)
        }
        for character in text {
            if character.isLetter, character == run?.letter {
                run?.count += 1
            } else {
                flush()
                run = character.isLetter ? (character, 1) : nil
                if !character.isLetter { result.append(character) }
            }
        }
        flush()
        return result
    }

    /// Inserts a space before each capitalized word inside a longer one, so "ShitArt" and "SHITArt" read as two words.
    private static func separatingCapitalizedWords(in name: String) -> String {
        let characters = Array(name)
        var result = ""
        var word = ""
        for (index, character) in characters.enumerated() {
            if index > 0, character.isUppercase, !namePrefixes.contains(word.lowercased()) {
                let previous = characters[index - 1]
                let next = index + 1 < characters.count ? characters[index + 1] : nil
                if previous.isLowercase || (previous.isUppercase && next?.isLowercase == true) {
                    result.append(" ")
                    word = ""
                }
            }
            result.append(character)
            word = character.isLetter ? word + String(character) : ""
        }
        return result
    }

    private static func matches(_ name: String) -> Bool {
        let words = tokens(in: name[...])
        for start in words.indices {
            var phrase = String(words[start])
            if blocked.contains(phrase) || matchesVariant(of: phrase) { return true }
            let end = min(words.count, start + maxPhraseLength)
            for index in (start + 1)..<end {
                phrase += " " + words[index]
                if blocked.contains(phrase) { return true }
            }
        }

        // Check punctuation inserted inside a word without matching substrings of other words.
        for chunk in name.split(whereSeparator: \.isWhitespace) {
            let parts = tokens(in: chunk)
            if parts.count > 1 && blocked.contains(parts.joined()) { return true }
            if chunk.contains("*") && matchesMaskedTerm(chunk.filter { $0.isLetter || $0 == "*" }) { return true }
        }
        return words.count > 1 && words.allSatisfy { $0.count == 1 } && blocked.contains(words.joined())
    }

    /// Checks one word for a plural of a blocked word, an embedded term, or "ph" and "v" written for "f" and "u".
    /// The plural and sound-alike checks skip short words, which collide with names such as Phuc.
    private static func matchesVariant(of word: String) -> Bool {
        let stem = String(word.dropLast())
        if word.count >= 5, word.hasSuffix("s"), !stem.hasSuffix("s"), blocked.contains(stem) { return true }
        var remainder = word
        for exception in embeddedExceptions { remainder = remainder.replacingOccurrences(of: exception, with: " ") }
        if embeddedTerms.contains(where: remainder.contains) { return true }
        let soundAlike = word.replacingOccurrences(of: "ph", with: "f").replacingOccurrences(of: "v", with: "u")
        return soundAlike != word && soundAlike.count >= 4 && blocked.contains(soundAlike)
    }

    /// Treats each asterisk as one hidden letter, so "f*ck" matches "fuck". At least three letters must be visible.
    private static func matchesMaskedTerm(_ masked: String) -> Bool {
        guard masked.filter(\.isLetter).count >= 3 else { return false }
        return blocked.contains { term in
            term.count == masked.count && zip(term, masked).allSatisfy { $1 == "*" || $0 == $1 }
        }
    }

    private static func tokens(in text: Substring) -> [Substring] {
        text.split { !$0.isLetter && !$0.isNumber }
    }
}

// Derived from English terms rated 2 by cuss 2.2.0 (https://github.com/words/cuss).
// The terms Dong, Fu, and Ho are omitted because they are common personal names.
/*
(The MIT License)

Copyright (c) 2016 Titus Wormer <tituswormer@gmail.com>

Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
'Software'), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED 'AS IS', WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
*/
private extension ProfileName {
    static let blocked: Set<String> = [
        "abeed", "africoon", "alligator bait", "alligatorbait", "analannie",
        "arabush", "arabushs", "argie", "armo", "armos",
        "arse", "arse bandit", "arsehole", "ass", "assbagger",
        "assblaster", "assclown", "asscowboy", "asses", "assfuck",
        "assfucker", "asshat", "asshole", "assholes", "asshore",
        "assjockey", "asskiss", "asskisser", "assklown", "asslick",
        "asslicker", "asslover", "assman", "assmonkey", "assmunch",
        "assmuncher", "asspacker", "asspirate", "asspuppies", "assranger",
        "asswhore", "asswipe", "backdoorman", "badfuck", "balllicker",
        "barelylegal", "barf", "barface", "barfface", "bastard",
        "bastards", "batty boy", "bazongas", "bazooms", "beanbag",
        "beanbags", "beaner", "beaners", "beaney", "beaneys",
        "beatoff", "beatyourmeat", "biatch", "bigass", "bigbastard",
        "bigbutt", "bitch", "bitcher", "bitches", "bitchez",
        "bitchin", "bitching", "bitchslap", "bitchy", "biteme",
        "bloody hell", "blowjob", "bluegum", "bluegums", "boang",
        "boche", "boches", "bogan", "bohunk", "bollick",
        "bollock", "bollocks", "boner", "bong", "boobies",
        "booby", "boody", "boong", "boonga", "boongas",
        "boongs", "boonie", "boonies", "bootlip", "bootlips",
        "booty", "bootycall", "bosche", "bosches", "boschs",
        "brea5t", "breastjob", "breastlover", "breastman", "buddhahead",
        "buddhaheads", "buffies", "bufter", "bufty", "bugger",
        "buggered", "buggery", "bule", "bules", "bullcrap",
        "bulldike", "bulldyke", "bullshit", "bum boy", "bum chum",
        "bum robber", "bumblefuck", "bumfuck", "bung", "bunga",
        "bungas", "bunghole", "burr head", "burr heads", "burrhead",
        "burrheads", "butchbabes", "butchdike", "butchdyke", "buttbang",
        "buttface", "buttfuck", "buttfucker", "buttfuckers", "butthead",
        "buttman", "buttmunch", "buttmuncher", "buttpirate", "buttstain",
        "byatch", "cacker", "camel jockey", "camel jockeys", "cameljockey",
        "cameltoe", "carpetmuncher", "carruth", "chav", "cheese eating surrender monkey",
        "cheese eating surrender monkies", "cheeseeating surrender monkey", "cheeseeating surrender monkies",
        "cheesehead", "cheeseheads", "cherrypopper", "chi chi man", "chickslick",
        "china swede", "china swedes", "chinaman", "chinamen", "chinaswede",
        "chinaswedes", "ching chong", "ching chongs", "chingchong", "chingchongs",
        "chink", "chinks", "chinky", "choad", "chode",
        "chonkies", "chonky", "chonkys", "christ killer", "christ killers",
        "chug", "chugs", "chunger", "chungers", "chunkies",
        "chunky", "chunkys", "clamdigger", "clamdiver", "clansman",
        "clansmen", "clanswoman", "clanswomen", "clogwog", "cockblock",
        "cockblocker", "cockcowboy", "cockfight", "cockhead", "cockknob",
        "cocklicker", "cocklover", "cocknob", "cockqueen", "cockrider",
        "cocksman", "cocksmith", "cocksmoker", "cocksucer", "cocksuck",
        "cocksucked", "cocksucker", "cocksucking", "cocktease", "cocky",
        "cohee", "commie", "coolie", "coolies", "cooly",
        "coon", "coon ass", "coon asses", "coonass", "coonasses",
        "coondog", "coons", "cornhole", "cracka", "crackwhore",
        "crap", "crapola", "crapper", "crappy", "crotchjockey",
        "crotchmonkey", "crotchrot", "cum", "cumbubble", "cumfest",
        "cumjockey", "cumm", "cummer", "cumming", "cumquat",
        "cumqueen", "cumshot", "cunn", "cunntt", "cunt",
        "cunteyed", "cuntfuck", "cuntfucker", "cuntlick", "cuntlicker",
        "cuntlicking", "cuntsucker", "curry muncher", "curry munchers", "currymuncher",
        "currymunchers", "cushi", "cushis", "cyberslimer", "dago",
        "dagos", "dahmer", "dammit", "damn", "damnit",
        "darkey", "darkeys", "darkie", "darkies", "darky",
        "datnigga", "deapthroat", "deepthroat", "dego", "degos",
        "diaper head", "diaper heads", "diaperhead", "diaperheads", "dickbrain",
        "dickforbrains", "dickhead", "dickless", "dicklick", "dicklicker",
        "dickman", "dickwad", "dickweed", "diddle", "dingleberry",
        "dink", "dinks", "dipshit", "dipstick", "dix",
        "dixiedike", "dixiedyke", "doggiestyle", "doggystyle", "doodoo",
        "dope", "dot head", "dot heads", "dothead", "dotheads",
        "dragqueen", "dragqween", "dripdick", "dumb", "dumbass",
        "dumbbitch", "dumbfuck", "dune coon", "dune coons", "dyefly",
        "dyke", "easyslut", "eatballs", "eatme", "eatpussy",
        "eight ball", "eight balls", "ero", "esqua", "evl",
        "exkwew", "facefucker", "faeces", "fag", "fagging",
        "faggot", "fagot", "fags", "fannyfucker", "farty",
        "fastfuck", "fatah", "fatass", "fatfuck", "fatfucker",
        "fatso", "fckcum", "felch", "felcher", "felching",
        "fellatio", "feltch", "feltcher", "feltching", "fingerfuck",
        "fingerfucked", "fingerfucker", "fingerfuckers", "fingerfucking", "fister",
        "fistfuck", "fistfucked", "fistfucker", "fistfucking", "fisting",
        "flange", "floo", "flydie", "flydye", "fok",
        "footfuck", "footfucker", "footlicker", "footstar", "forni",
        "freakfuck", "freakyfucker", "freefuck", "fubar", "fuc",
        "fucck", "fuck", "fucka", "fuckable", "fuckbag",
        "fuckbook", "fuckbuddy", "fucked", "fuckedup", "fucker",
        "fuckers", "fuckface", "fuckfest", "fuckfreak", "fuckfriend",
        "fuckhead", "fuckher", "fuckin", "fuckina", "fucking",
        "fuckingbitch", "fuckinnuts", "fuckinright", "fuckit", "fuckknob",
        "fuckme", "fuckmehard", "fuckmonkey", "fuckoff", "fuckpig",
        "fucks", "fucktard", "fuckwhore", "fuckyou", "fudge packer",
        "fudgepacker", "fugly", "fuk", "fuks", "funfuck",
        "fuuck", "gables", "gangbang", "gangbanged", "gangbanger",
        "gangsta", "gator bait", "gatorbait", "gaymuthafuckinwhore", "gaysex",
        "geez", "geezer", "geni", "getiton", "ginzo",
        "ginzos", "gipp", "gippo", "gippos", "gipps",
        "givehead", "glazeddonut", "god damn", "godammit", "goddamit",
        "goddammit", "goddamn", "goddamned", "goddamnes", "goddamnit",
        "goddamnmuthafucker", "goldenshower", "golliwog", "golliwogs", "gonorrehea",
        "gook", "gook eye", "gook eyes", "gookeye", "gookeyes",
        "gookies", "gooks", "gooky", "gora", "goras",
        "gotohell", "greaseball", "greaseballs", "greaser", "greasers",
        "gringo", "gringos", "groid", "groids", "gubba",
        "gubbas", "gubs", "gummer", "gwailo", "gwailos",
        "gweilo", "gweilos", "gyopo", "gyopos", "gyp",
        "gyped", "gypo", "gypos", "gypp", "gypped",
        "gyppie", "gyppies", "gyppo", "gyppos", "gyppy",
        "gyppys", "gypsies", "gypsy", "gypsys", "hadji",
        "hadjis", "hairyback", "hairybacks", "haji", "hajis",
        "hajji", "hajjis", "half breed", "half caste", "halfbreed",
        "halfcaste", "handjob", "haole", "haoles", "hapa",
        "hardon", "headfuck", "hebe", "hebes", "heeb",
        "heebs", "hell", "hillbillies", "hillbilly", "hindoo",
        "hiscock", "hitlerism", "hitlerist", "hobo", "hodgie",
        "hoes", "holestuffer", "homo", "homobangers", "honger",
        "honkers", "honkey", "honkeys", "honkie", "honkies",
        "honky", "hooker", "hookers", "hooters", "hore",
        "hori", "horis", "hork", "horney", "horniest",
        "horseshit", "hosejob", "hoser", "hotdamn", "hotpussy",
        "hottotrot", "hussy", "hymie", "hymies", "iblowu",
        "idiot", "ikeymo", "ikeymos", "ikwe", "indon",
        "indons", "injun", "injuns", "insest", "intheass",
        "inthebuff", "jackass", "jackoff", "jackshit", "jacktheripper",
        "jap", "japcrap", "japie", "japies", "japs",
        "jebus", "jeez", "jerkoff", "jewboy", "jewed",
        "jewess", "jig", "jiga", "jigaboo", "jigaboos",
        "jigarooni", "jigaroonis", "jigg", "jigga", "jiggabo",
        "jiggabos", "jiggas", "jigger", "jiggers", "jiggs",
        "jiggy", "jigs", "jijjiboo", "jijjiboos", "jimfish",
        "jism", "jiz", "jizim", "jizjuice", "jizm",
        "jizz", "jizzim", "jizzum", "juggalo", "jungle bunnies",
        "jungle bunny", "junglebunny", "kacap", "kacapas", "kacaps",
        "kaffer", "kaffir", "kaffre", "kafir", "kanake",
        "katsap", "katsaps", "khokhol", "khokhols", "kigger",
        "kike", "kikes", "kimchis", "kissass", "kkk",
        "klansman", "klansmen", "klanswoman", "klanswomen", "kondum",
        "koon", "krap", "krappy", "krauts", "kuffar",
        "kum", "kumbubble", "kumbullbe", "kummer", "kumming",
        "kumquat", "kums", "kunilingus", "kunnilingus", "kunt",
        "kushi", "kushis", "kwa", "kwai lo", "kwai los",
        "kyke", "kykes", "kyopo", "kyopos", "lebo",
        "lebos", "lesbain", "lesbayn", "lesbin", "lesbo",
        "lez", "lezbe", "lezbefriends", "lezbo", "lezz",
        "lezzo", "lickme", "limey", "limpdick", "limy",
        "livesex", "loadedgun", "looser", "loser", "lovebone",
        "lovegoo", "lovegun", "lovejuice", "lovemuscle", "lovepistol",
        "loverocket", "lowlife", "lubejob", "lubra", "luckycammeltoe",
        "lugan", "lugans", "mabuno", "mabunos", "macaca",
        "macacas", "magicwand", "mahbuno", "mahbunos", "mams",
        "manhater", "manpaste", "mastabate", "mastabater", "masterbate",
        "masterblaster", "mastrabator", "masturbate", "masturbating", "mattressprincess",
        "mau mau", "mau maus", "maumau", "maumaus", "meatbeatter",
        "meatrack", "mgger", "mggor", "mickeyfinn", "milf",
        "mockey", "mockie", "mocky", "mofo", "moky",
        "moneyshot", "moon cricket", "moon crickets", "mooncricket", "mooncrickets",
        "moron", "moskal", "moskals", "moslem", "mosshead",
        "mothafuck", "mothafucka", "mothafuckaz", "mothafucked", "mothafucker",
        "mothafuckin", "mothafucking", "mothafuckings", "motherfuck", "motherfucked",
        "motherfucker", "motherfuckin", "motherfucking", "motherfuckings", "motherlovebone",
        "muff", "muffdive", "muffdiver", "muffindiver", "mufflikcer",
        "mulatto", "muncher", "munt", "mzungu", "mzungus",
        "nastybitch", "nastyho", "nastyslut", "nastywhore", "negres",
        "negress", "negro", "negroes", "negroid", "negros",
        "nig", "nigar", "nigars", "nigers", "nigette",
        "nigettes", "nigg", "nigga", "niggah", "niggahs",
        "niggar", "niggaracci", "niggard", "niggarded", "niggarding",
        "niggardliness", "niggardlinesss", "niggards", "niggars", "niggas",
        "niggaz", "nigger", "niggerhead", "niggerhole", "niggers",
        "niggle", "niggled", "niggles", "niggling", "nigglings",
        "niggor", "niggress", "niggresses", "nigguh", "nigguhs",
        "niggur", "niggurs", "niglet", "nignog", "nigor",
        "nigors", "nigr", "nigra", "nigras", "nigre",
        "nigres", "nigress", "nigs", "nip", "nittit",
        "nlgger", "nlggor", "nofuckingway", "nookey", "nookie",
        "noonan", "nudger", "nutfucker", "ontherag", "orga",
        "orgasim", "paki", "pakis", "palesimian", "pancake face",
        "pancake faces", "pansies", "pansy", "panti", "payo",
        "peckerwood", "pedo", "peehole", "peepee", "peepshpw",
        "peni5", "perv", "phuk", "phuked", "phuking",
        "phukked", "phukking", "phungky", "phuq", "pi55",
        "picaninny", "piccaninny", "pickaninnies", "pickaninny", "piefke",
        "piefkes", "piker", "pikey", "piky", "pillow biter",
        "pimp", "pimped", "pimper", "pimpjuic", "pimpjuice",
        "pimpsimp", "pindick", "piss", "piss off", "pissed",
        "pisser", "pisses", "pisshead", "pissin", "pissing",
        "pissoff", "pocha", "pochas", "pocho", "pochos",
        "pocketpool", "pohm", "pohms", "polack", "polacks",
        "pollock", "pollocks", "pom", "pommie", "pommie grant",
        "pommie grants", "pommies", "pommy", "poms", "poo",
        "poof", "poofta", "poofter", "poon", "poontang",
        "poop", "pooper", "pooperscooper", "pooping", "poorwhitetrash",
        "popimp", "porch monkey", "porch monkies", "porchmonkey", "porn",
        "pornking", "porno", "pornprincess", "prairie nigger", "prairie niggers",
        "pric", "prick", "prickhead", "pu55i", "pu55y",
        "pubiclice", "pud", "pudboy", "pudd", "puddboy",
        "puke", "puntang", "purinapricness", "puss", "pussie",
        "pussies", "pussy", "pussyeater", "pussyfucker", "pussylicker",
        "pussylips", "pussylover", "pussypounder", "pusy", "quashie",
        "queef", "quickie", "quim", "ra8s", "raghead",
        "ragheads", "rape", "raper", "rapist", "rearend",
        "rearentry", "redleg", "redlegs", "redneck", "rednecks",
        "redskin", "redskins", "reefer", "reestie", "rentafuck",
        "rere", "retard", "retarded", "rigger", "rimjob",
        "rimming", "round eyes", "roundeye", "russki", "russkie",
        "sadis", "sadom", "sambo", "sambos", "samckdaddy",
        "sand nigger", "sand niggers", "sandm", "sandnigger", "scallywag",
        "schlong", "schvartse", "schvartsen", "schwartze", "schwartzen",
        "screwyou", "seppo", "seppos", "sexed", "sexfarm",
        "sexhound", "sexing", "sexkitten", "sexpot", "sexslave",
        "sextogo", "sexwhore", "sexymoma", "sexyslim", "shaggin",
        "shagging", "shat", "shav", "shawtypimp", "sheeney",
        "shhit", "shiksa", "shit", "shitcan", "shitdick",
        "shite", "shiteater", "shited", "shitface", "shitfaced",
        "shitfit", "shitforbrains", "shitfuck", "shitfucker", "shitfull",
        "shithapens", "shithappens", "shithead", "shithouse", "shiting",
        "shitlist", "shitola", "shitoutofluck", "shits", "shitstain",
        "shitted", "shitter", "shitting", "shitty", "shortfuck",
        "shylock", "shylocks", "sissy", "sixsixsix", "sixtynine",
        "sixtyniner", "skank", "skankbitch", "skankfuck", "skankwhore",
        "skanky", "skankybitch", "skankywhore", "skinflute", "skum",
        "skumbag", "skwa", "skwe", "slanteye", "slanty",
        "slapper", "slave", "slavedriver", "sleezebag", "sleezeball",
        "slideitin", "slimeball", "slimebucket", "slopehead", "slopeheads",
        "sloper", "slopers", "slopey", "slopeys", "slopies",
        "slopy", "slut", "sluts", "slutt", "slutting",
        "slutty", "slutwear", "slutwhore", "smackthemonkey", "smut",
        "snatchpatch", "snowback", "snownigger", "sodomise", "sodomize",
        "sodomy", "sonofabitch", "sonofbitch", "sooties", "sooty",
        "spaghettibender", "spaghettinigger", "spankthemonkey", "spearchucker", "spearchuckers",
        "spermacide", "spermbag", "spermhearder", "spermherder", "spic",
        "spick", "spicks", "spics", "spig", "spigotty",
        "spik", "spit", "spitter", "splittail", "spooge",
        "spreadeagle", "spunk", "spunky", "sqeh", "squa",
        "squarehead", "squareheads", "squaw", "squinty", "stringer",
        "stripclub", "stuinties", "stupid", "stupidfuck", "stupidfucker",
        "suckdick", "sucker", "suckme", "suckmyass", "suckmydick",
        "suckmytit", "suckoff", "swallower", "swalow", "swamp guinea",
        "swamp guineas", "tacohead", "tacoheads", "taff", "tang",
        "tar babies", "tar baby", "tarbaby", "tard", "teste",
        "thicklip", "thicklips", "thirdeye", "thirdleg", "threeway",
        "timber nigger", "timber niggers", "timbernigger", "tinker", "tinkers",
        "titbitnipply", "titfuck", "titfucker", "titfuckin", "titjob",
        "titlicker", "titlover", "tittie", "titties", "titty",
        "tongethruster", "tonguethrust", "tonguetramp", "tortur", "tosser",
        "towel head", "towel heads", "towelhead", "trailertrash", "trannie",
        "tranny", "transvestite", "triplex", "tuckahoe", "tunneloflove",
        "turnon", "twat", "twink", "twinkie", "twobitwhore",
        "uck", "ukrop", "uncle tom", "unfuckable", "upskirt",
        "uptheass", "upthebutt", "usama", "vibr", "vibrater",
        "virginbreaker", "vomit", "wab", "wank", "wanker",
        "wanking", "waysted", "weenie", "weewee", "welcher",
        "welfare", "wetb", "wetback", "wetbacks", "wetspot",
        "whacker", "whash", "whigger", "whiggers", "whiskeydick",
        "whiskydick", "white trash", "whitenigger", "whitetrash", "whitey",
        "whiteys", "whities", "whiz", "whop", "whore",
        "whorefucker", "whorehouse", "wigga", "wiggas", "wigger",
        "wiggers", "willie", "williewanker", "wn", "wog",
        "wogs", "wop", "wtf", "wuss", "wuzzie",
        "xkwe", "yank", "yanks", "yarpie", "yarpies",
        "yellowman", "yid", "yids", "zigabo", "zigabos",
        "zipperhead", "zipperheads"
    ]
}
