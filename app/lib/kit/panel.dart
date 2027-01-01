import 'package:flutter/widgets.dart' show IconData;

const panelVersion = 1;
const maxPanelControls = 64;
const maxPanelLabel = 256;

sealed class PanelControl {
  const PanelControl();
}

class PanelButton extends PanelControl {
  const PanelButton({required this.id, required this.label, required this.icon, this.danger = false});

  final String id;
  final String label;
  final IconData icon;
  final bool danger;
}

class PanelRow extends PanelControl {
  const PanelRow({required this.main, this.side});

  final PanelButton main;
  final PanelButton? side;
}

class PanelDivider extends PanelControl {
  const PanelDivider();
}

class PanelSlot extends PanelControl {
  const PanelSlot(this.id);

  final String id;
}

typedef PanelPress = ({String panel, String control});

class PanelDescription {
  const PanelDescription({required this.version, required this.id, required this.controls});

  final int version;
  final String id;
  final List<PanelControl> controls;

  String? get problem {
    if (version != panelVersion) return 'version $version is not supported';
    if (controls.length > maxPanelControls) return 'more than $maxPanelControls controls';
    bool outside(String text) => text.trim().isEmpty || text.length > maxPanelLabel;
    const size = 'must have 1 to $maxPanelLabel characters';
    if (outside(id)) return 'the panel id $size';
    final ids = <String>{};
    String? idProblem(String id) => outside(id) ? 'an id $size' : ids.add(id) ? null : 'id $id is used twice';
    String? buttonProblem(PanelButton button) =>
        idProblem(button.id) ??
        (outside(button.label) ? 'the label of ${button.id} $size' : null);
    for (final control in controls) {
      final problem = switch (control) {
        PanelButton() => buttonProblem(control),
        PanelRow(:final main, :final side) => buttonProblem(main) ?? (side == null ? null : buttonProblem(side)),
        PanelSlot(:final id) => idProblem(id),
        PanelDivider() => null,
      };
      if (problem != null) return problem;
    }
    return null;
  }
}
