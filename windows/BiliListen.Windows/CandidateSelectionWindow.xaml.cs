using System.Windows;
using System.Windows.Input;

namespace BiliListen.Windows;

public partial class CandidateSelectionWindow : Window
{
    internal CandidateSelectionWindow(
        IReadOnlyList<LyricMatch> candidates, LyricMatch? selectedMatch)
    {
        InitializeComponent();
        CandidatesList.ItemsSource = candidates;
        CandidatesList.SelectedItem = selectedMatch is null
            ? candidates.FirstOrDefault()
            : candidates.FirstOrDefault(candidate => ReferenceEquals(candidate, selectedMatch)) ??
              candidates.FirstOrDefault();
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
