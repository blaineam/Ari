import Foundation

struct Message: Hashable, Codable {
    var id = UUID()
    var content: String
    var isCurrentUser: Bool
}

let defaultMessage = Message(content: "How can I help?", isCurrentUser: false)

struct SuggestedMessage: Hashable {
    var id = UUID()
    var header: String
    var body: String
}

let randomPrompts: [SuggestedMessage] = [
    SuggestedMessage(header: "Create a workout plan", body: "for resistance training"),
    SuggestedMessage(header: "Tell me a fun fact", body: "about the San Antonio Spurs"),
    SuggestedMessage(header: "Write a thank-you note", body: "to my interviewer"),
    SuggestedMessage(header: "Help me pick", body: "a gift for my dad who loves fishing"),
    SuggestedMessage(header: "Plan a trip", body: "to explore the rock formations of Cappadocia, Turkey"),
    SuggestedMessage(header: "Write a spreadsheet formula", body: "to convert a date to a weekday"),
    SuggestedMessage(header: "Brainstorm names", body: "for my fantasy football team with a frog theme"),
    SuggestedMessage(header: "Plan a trip", body: "to see the northern lights in Norway"),
    SuggestedMessage(header: "Write an email", body: "to request a quote from local plumbers"),
    SuggestedMessage(header: "Brainstorm names", body: "for a non-alcoholic cocktail with Coke and pomegran..."),
    SuggestedMessage(header: "Suggest some codenames", body: "for a project introducing flexible work arrangements"),
    SuggestedMessage(header: "Write a message", body: "that goes with a kitten gif for a friend on a rough day"),
    SuggestedMessage(header: "Compare marketing strategies", body: "for sunglasses for Gen Z and Millennials"),
    SuggestedMessage(header: "Make a content strategy", body: "for a newsletter featuring free local weekend events"),
    SuggestedMessage(header: "Make a meal plan", body: "for someone who has a milk allergy"),
]

enum DataSource {
    static let messages: [Message] = [
        defaultMessage,
    ]
    static let AppStorePreviewMessages: [Message] = [
        defaultMessage,
        Message(content: "Who are you?", isCurrentUser: true),
        Message(content: "I'm an Al language model called Ari, here to assist and answer your questions to the best of my abilities. I'm designed to provide helpful and informative responses based on the input that you provide. Feel free to ask me anything!", isCurrentUser: false),
    ]
}
