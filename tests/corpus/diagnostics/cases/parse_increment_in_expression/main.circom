pragma circom 2.0.0;
template A() {
    var i = 0;
    var j = i++ + 1;
}
component main = A();
