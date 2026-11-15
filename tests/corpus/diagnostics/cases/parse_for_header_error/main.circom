pragma circom 2.0.0;
template A() {
    var x = 0;
    for (var i = 0 i < 3; i++) { x += i; }
}
component main = A();
