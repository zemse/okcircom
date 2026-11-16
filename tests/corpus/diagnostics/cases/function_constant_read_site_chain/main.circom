pragma circom 2.2.3;
function f() {
    var x = 2;
    {
        var d = 4 \ (x - 1);
        var c = d;
        {
            var x = 1;
            return c + 1;
        }
    }
    x = 3;
    return 0;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f();
}
component main = T();
