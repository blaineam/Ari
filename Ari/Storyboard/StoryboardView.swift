//
//  StoryboardView.swift
//  Ari
//
//  The entry point into the studio.
//
//  What used to live here was a form: shots as rows of text fields, stacked
//  down a sheet. It described a film accurately and was no use for making one,
//  because the two questions you ask constantly — what does the cut look like
//  now, and how much longer — were the two it couldn't answer. The studio in
//  FilmStudio.swift answers both; this is just the name the rest of the app
//  already calls it by.
//

import SwiftUI

struct StoryboardListView: View {
    var body: some View {
        FilmStudioView()
            .requiresAriPro(.filmStudio, fillsSpace: true)
    }
}
