import 'package:units/units.dart';

/// The area of a square of side [side], in [unit] squared.
String squareArea(int side, String unit) {
  final area = side * side; // covered
  return '$area ${squared(unit)}'; // covered
}

/// The area of a rectangle, which the test never asks for.
String rectangleArea(int width, int height, String unit) {
  final area = width * height; // uncovered
  return '$area ${squared(unit)}'; // uncovered
}

/// The longer side of a rectangle; the test asks only of a wide one, so the
/// statement for a wide one runs and the one for a tall one never does.
int longer(int width, int height) {
  if (width >= height) return width; // branch taken
  if (width < height) return height; // branch not taken
  return width;
}
