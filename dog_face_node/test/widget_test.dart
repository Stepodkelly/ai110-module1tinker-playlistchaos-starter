// Smoke test for the Dog Face node UI.
//
// Passing `camera: null` exercises the no-camera path, so the test never
// touches the camera/audio platform plugins — it just verifies the dog face
// renders on a clean white scaffold.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dog_face_node/main.dart';

void main() {
  testWidgets('renders the dog face on a white background',
      (WidgetTester tester) async {
    await tester.pumpWidget(const DogFaceApp(camera: null));
    await tester.pump();

    // The controller and the static dog face image should be present.
    expect(find.byType(DogFaceController), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);

    // Scaffold background is white.
    final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
    expect(scaffold.backgroundColor, Colors.white);

    // Without a camera there is no permission denial prompt.
    expect(find.text('Grant camera access'), findsNothing);
  });
}
