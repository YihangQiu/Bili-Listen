using System.Windows;
using System.Windows.Input;

namespace BiliListen.Windows;

public partial class CandidateSelectionWindow : Window
{
    internal CandidateSelectionWindow(IReadOnlyList<LyricMatch> candidates)
    {
        InitializeComponent();
        CandidatesList.ItemsSource = candidates;
        if (candidates.Count > 0)
            CandidatesList.SelectedIndex = 0;
    }

    internal LyricMatch? SelectedMatch => CandidatesList.SelectedItem as LyricMatch;

    private void UseSelected_Click(object sender, RoutedEventArgs e)
    {
        if (SelectedMatch is not null)
            DialogResult = true;
    }

    private void CandidatesList_MouseDoubleClick(object sender, MouseButtonEventArgs e)
    {
        if (SelectedMatch is not null)
            DialogResult = true;
    }
}
