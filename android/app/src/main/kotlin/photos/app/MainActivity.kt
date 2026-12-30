package photos.app

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import photos.app.PhotosModel.Access
import photos.app.ui.AppTheme
import photos.app.ui.RootScreen

class MainActivity : ComponentActivity() {
    private val model: PhotosModel by viewModels()

    private val request = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        val access = currentAccess()
        when {
            access != Access.UNKNOWN -> {
                model.accessChanged(access)
                // The person may have chosen other photos without changing the kind of access.
                model.reload()
            }
            // Android stops showing its dialog after the second no, only the settings help then.
            else -> model.accessChanged(if (canAskAgain()) Access.DENIED else Access.BLOCKED)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        setContent {
            AppTheme { RootScreen(model, ::askForAccess) }
        }
    }

    override fun onResume() {
        super.onResume()
        model.accessChanged(currentAccess())
    }

    private fun askForAccess() {
        request.launch(
            when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE -> arrayOf(
                    Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO,
                    Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED, Manifest.permission.ACCESS_MEDIA_LOCATION,
                )
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU -> arrayOf(
                    Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO, Manifest.permission.ACCESS_MEDIA_LOCATION,
                )
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.R -> arrayOf(
                    Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.ACCESS_MEDIA_LOCATION,
                )
                else -> arrayOf(
                    Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.WRITE_EXTERNAL_STORAGE, Manifest.permission.ACCESS_MEDIA_LOCATION,
                )
            },
        )
    }

    private val mainPermission
        get() = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) Manifest.permission.READ_MEDIA_IMAGES else Manifest.permission.READ_EXTERNAL_STORAGE

    private fun canAskAgain() = shouldShowRequestPermissionRationale(mainPermission)

    private fun isGranted(permission: String) = checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    private fun currentAccess() = when {
        isGranted(mainPermission) -> Access.ALL
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE && isGranted(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED) -> Access.SOME
        else -> Access.UNKNOWN
    }
}
