//
//  ProjectDecisionRuleTests.swift
//  OSKOTests
//
//  Rule-based extraction of projects and decisions (ES + EN): precision over recall.
//

import Foundation
import Testing
@testable import OSKO

@Suite("RuleBasedFactExtractor projects and decisions")
struct ProjectDecisionRuleTests {
    private let positives: [(String, String, String, String)] = [
        // (text, type, key, content)
        ("estoy construyendo una app de recetas con SwiftUI", "project", "project/app-de-recetas", "El usuario está construyendo una app de recetas con SwiftUI"),
        ("Estoy construyendo una app de recetas con SwiftUI.", "project", "project/app-de-recetas", "El usuario está construyendo una app de recetas con SwiftUI"),
        ("estoy desarrollando una aplicación de finanzas", "project", "project/aplicacion-de-finanzas", "El usuario está desarrollando una aplicación de finanzas"),
        ("estoy armando una tienda online", "project", "project/tienda-online", "El usuario está armando una tienda online"),
        ("estoy creando un juego de plataformas", "project", "project/juego-de-plataformas", "El usuario está creando un juego de plataformas"),
        ("estoy haciendo un bot de Telegram", "project", "project/bot-de-telegram", "El usuario está haciendo un bot de Telegram"),
        ("ahora estoy construyendo un sitio web para mi hermano", "project", "project/sitio-web-para", "El usuario está construyendo un sitio web para mi hermano"),
        ("estoy trabajando en una startup de logística", "project", "project/startup-de-logistica", "El usuario está trabajando en una startup de logística"),
        ("estoy trabajando en Notion Clone", "project", "project/notion-clone", "El usuario está trabajando en Notion Clone"),
        ("estoy trabajando en mi tesis", "project", "project/mi-tesis", "El usuario está trabajando en mi tesis"),
        ("estoy programando un compilador de juguete", "project", "project/compilador-de-juguete", "El usuario está programando un compilador de juguete"),
        ("estoy diseñando una plataforma de cursos", "project", "project/plataforma-de-cursos", "El usuario está diseñando una plataforma de cursos"),
        ("actualmente estoy desarrollando una API en Rust", "project", "project/api-en-rust", "El usuario está desarrollando una API en Rust"),
        ("hola, estoy construyendo un videojuego en Unity", "project", "project/videojuego-en-unity", "El usuario está construyendo un videojuego en Unity"),
        ("estoy construyendo un backend en Go, pero me falta tiempo", "project", "project/backend-en-go", "El usuario está construyendo un backend en Go"),
        ("estoy montando un blog sobre cocina", "project", "project/blog-sobre-cocina", "El usuario está montando un blog sobre cocina"),
        ("I'm building a recipe app with SwiftUI", "project", "project/recipe-app-with", "The user is building a recipe app with SwiftUI"),
        ("I am building a recipe app with SwiftUI", "project", "project/recipe-app-with", "The user is building a recipe app with SwiftUI"),
        ("I'm currently developing a CLI tool for notes", "project", "project/cli-tool-for", "The user is developing a CLI tool for notes"),
        ("I'm working on a startup for logistics", "project", "project/startup-for-logistics", "The user is working on a startup for logistics"),
        ("I'm working on Project Atlas", "project", "project/project-atlas", "The user is working on Project Atlas"),
        ("I'm creating a game in Godot", "project", "project/game-in-godot", "The user is creating a game in Godot"),
        ("I'm making a website for my bakery", "project", "project/website-for-my", "The user is making a website for my bakery"),
        ("im building a dashboard for sales", "project", "project/dashboard-for-sales", "The user is building a dashboard for sales"),
        ("mi proyecto se llama Atlas", "project", "project/atlas", "El proyecto del usuario se llama Atlas"),
        ("mi app se llama Cocina Fácil", "project", "project/cocina-facil", "La app del usuario se llama Cocina Fácil"),
        ("my project is called Atlas", "project", "project/atlas", "The user's project is called Atlas"),
        ("my app is named Kitchen Pal", "project", "project/kitchen-pal", "The user's app is called Kitchen Pal"),
        ("decidí que voy a usar Postgres para mi backend", "decision", "decision/backend", "El usuario decidió usar Postgres para su backend"),
        ("decidí usar Postgres para mi backend", "decision", "decision/backend", "El usuario decidió usar Postgres para su backend"),
        ("decidimos que vamos a usar Redis para el caché", "decision", "decision/cache", "El usuario decidió usar Redis para el caché"),
        ("decidimos usar Kotlin para la app móvil", "decision", "decision/app-movil", "El usuario decidió usar Kotlin para la app móvil"),
        ("voy a usar Docker para mi backend", "decision", "decision/backend", "El usuario decidió usar Docker para su backend"),
        ("voy a usar SwiftData para la persistencia", "decision", "decision/persistencia", "El usuario decidió usar SwiftData para la persistencia"),
        ("Voy a usar Tailwind para el frontend del sitio", "decision", "decision/frontend-del", "El usuario decidió usar Tailwind para el frontend del sitio"),
        ("decidí usar Rust", "decision", "decision/rust", "El usuario decidió usar Rust"),
        ("I decided to use Postgres for my backend", "decision", "decision/backend", "The user decided to use Postgres for their backend"),
        ("I decided to use Rust for the CLI", "decision", "decision/cli", "The user decided to use Rust for the CLI"),
        ("we decided to use Kafka for the event bus", "decision", "decision/event-bus", "The user decided to use Kafka for the event bus"),
        ("I decided to go with SwiftData for storage", "decision", "decision/storage", "The user decided to use SwiftData for storage"),
    ]

    @Test("Positive phrasings produce the expected typed fact")
    func positivesTable() {
        for (text, type, key, content) in positives {
            let facts = RuleBasedFactExtractor.extract(from: text)
            let match = facts.first { $0.type.rawValue == type }
            #expect(match != nil, "no \(type) fact for: \(text) -> \(facts)")
            guard let match else { continue }
            #expect(match.topicKey == key, "key for: \(text) -> \(match.topicKey)")
            #expect(match.content == content, "content for: \(text) -> \(match.content)")
        }
    }

    private let negatives: [String] = [
        // questions
        "¿estoy construyendo una app de recetas?", "estoy construyendo una app de recetas?", "¿en qué estoy trabajando?",
        "¿decidí usar Postgres para mi backend?", "¿qué decidí sobre el backend?", "what am I building?", "am I building an app?",
        "did I decide to use Postgres for my backend?", "¿estás construyendo una app?", "estás construyendo una app de recetas?",
        "¿voy a usar Postgres para mi backend?", "¿mi proyecto se llama Atlas?",
        // negations
        "no estoy construyendo nada", "no estoy construyendo una app de recetas", "no estoy trabajando en ninguna startup",
        "I'm not building a recipe app", "I'm not working on a startup", "no voy a usar Postgres para mi backend",
        "no decidí usar Postgres para mi backend", "I didn't decide to use Postgres for my backend",
        // hypotheticals, hedges
        "si decidiera usar Postgres para mi backend", "si estoy construyendo una app de recetas no lo sé", "tal vez estoy construyendo una app de recetas",
        "quizás voy a usar Postgres para mi backend", "imagina que estoy construyendo una app de recetas", "if I decided to use Postgres for my backend",
        "maybe I'm building a recipe app", "no sé si estoy construyendo una app de recetas", "suppose I decided to use Postgres for my backend",
        "por ejemplo, estoy construyendo una app de recetas",
        // other people, assistant
        "mi hermano está construyendo una app de recetas", "mi jefe decidió usar Postgres para el backend", "my brother is building a recipe app",
        "mi hermana y yo decidimos usar Postgres para el backend de ella", "tú estás construyendo una app", "estás construyendo una app de recetas",
        "my dad decided to use Postgres for his backend", "él decidió usar Postgres para su backend",
        // not projects
        "estoy haciendo la cena", "estoy haciendo ejercicio", "estoy haciendo una pausa", "estoy trabajando en equipo",
        "estoy trabajando en casa", "estoy trabajando en eso", "estoy trabajando en la oficina", "estoy armando un rompecabezas",
        "estoy creando conciencia", "estoy construyendo confianza", "I'm working on it", "I'm working on my feelings",
        "I'm making dinner", "I'm building muscle", "I'm making progress", "estoy construyendo contigo una idea",
        // job rules must not be shadowed
        "trabajo en una app de delivery",
        // bare "voy a usar" without a named tool or purpose
        "voy a usar el baño", "voy a usar mi laptop para trabajar", "voy a usar Postgres", "voy a usar la tarjeta para pagar",
        "I'm going to use Postgres for my backend", "decidí usar", "decidí que voy a",
        // past project talk
        "antes estaba construyendo una app de recetas", "when I was a kid I was building a treehouse",
    ]

    @Test("Negative phrasings never produce a project or decision fact")
    func negativesTable() {
        for text in negatives {
            let facts = RuleBasedFactExtractor.extract(from: text).filter { $0.type == .project || $0.type == .decision }
            #expect(facts.isEmpty, "unexpected fact for: \(text) -> \(facts)")
        }
    }

    @Test("Existing job rule is not regressed")
    func jobRuleIntact() {
        let facts = RuleBasedFactExtractor.extract(from: "trabajo en Google")
        #expect(facts.contains { $0.topicKey == "user/job" })
    }

    @Test("The same project mentioned again reuses the topic_key")
    func sameProjectSameKey() {
        let a = RuleBasedFactExtractor.extract(from: "estoy construyendo una app de recetas con SwiftUI")
        let b = RuleBasedFactExtractor.extract(from: "estoy desarrollando una app de recetas para iOS")
        #expect(a.first?.topicKey == b.first?.topicKey)
    }
}
